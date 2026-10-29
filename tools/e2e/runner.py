#!/usr/bin/env python3
"""Deployment-to-settlement acceptance on an owned, loopback-only Anvil fork."""
import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid
from datetime import datetime, timezone
from functools import lru_cache

from routes import address, words, encode, account_hops, candidates
from jit import winner, linear_recipe, verify_oracle, verify_failed_dispatch, flatten
import resources
import quote_gas
import malformed
import authorization
import upgrades
import delay
import safe

ROOT = Path(__file__).resolve().parents[2]
NATIVE = '0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
ZERO = '0x' + '00' * 32
# Public Anvil development identity, never a production signer.
MNEMONIC = 'test test test test test test test test test test test junk'
DEV_KEY = '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80'
SWAP = 'swap((address,address,uint256,uint256,address,uint256,bytes32,bytes32),bytes)'
SETTLED = 'SwapSettled(bytes32,address,address,(bytes32,bytes32,address,address,address,address,uint256,bytes32,address,uint256,uint256,uint256))'
ERRORS = {'minimum': 'MinOutNotMet(uint256,uint256)', 'expired': 'DeadlineExpired()',
          'paused': 'EntryPaused()', 'disabled': 'InvalidAdapter(uint16)',
          'stale_fee': 'FeePolicyMismatch()', 'stale_engine': 'ExecutionVersionMismatch(bytes32,bytes32)',
          'price': 'MinOutNotMet(uint256,uint256)', 'allowance': 'Error(string)',
          'balance': 'Error(string)', 'native_value': 'InvalidNativeValue()',
          'fee_disabled': 'FeePolicyUnavailable(bytes32)', 'recipient': 'NativePaymentFailed()',
          'malformed': 'MalformedRoute(uint256)', 'quote_baseline': 'QuoteFailed(uint16,uint16)',
          'minimum_one_above': 'MinOutNotMet(uint256,uint256)', 'deadline_one_late': 'DeadlineExpired()',
          'winner_failure': 'ExecutorFailed(uint16,uint8,uint16)',
          'child_oog_baseline': 'InsufficientQuoteGas()', 'gas_adjacent': 'InsufficientQuoteGas()',
          'quote_gas': 'InsufficientQuoteGas()', 'resource_limit': 'ResourceLimit()', 'resource_malformed': 'MalformedRoute(uint256)'}


class RunInterrupted(Exception):
    """An operator interruption must stop the suite, not merely fail one scenario."""


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def transaction_value(req):
    value = req.get('transactionValue', req['amountIn'] if req['tokenIn'] == NATIVE else 0)
    require(type(value) is int and 0 <= value < 2**256, 'invalid transaction value')
    return value


def verify_revert(actual, selector, expected_data=None):
    require(isinstance(actual, str) and actual.lower().startswith(selector.lower()),
            'unexpected revert selector: ' + str(actual))
    if expected_data is not None:
        require(actual.lower() == expected_data.lower(), 'unexpected revert arguments: ' + actual)


def verify_jit_condition(condition, quotes, threshold, winner):
    if condition is None:
        return
    require(len(quotes) > 1 and quotes[0] is not None, 'JIT condition needs an available baseline and candidates')
    baseline = quotes[0]
    better = [q for q in quotes[1:] if q is not None and q > baseline]
    if condition == 'tie':
        valid = all(q == baseline for q in quotes[1:]) and winner == 0
    elif condition == 'threshold-blocked':
        valid = threshold > 0 and bool(better) and winner == 0 and all(
            q * 10000 < baseline * (10000 + threshold) for q in better)
    elif condition == 'threshold-met':
        valid = threshold > 0 and winner != 0 and any(
            q * 10000 >= baseline * (10000 + threshold) for q in better)
    else:
        raise RuntimeError('unknown JIT condition')
    require(valid, 'JIT condition was not exercised: ' + condition)


def verify_swap_expectations(expectations, request, fee_bps, timestamp, settlement=None):
    if 'feeBps' in expectations:
        require(fee_bps == expectations['feeBps'], 'configured fee boundary was not exercised')
    if 'blockTimestamp' in expectations:
        require(timestamp == expectations['blockTimestamp'], 'deadline boundary was not exercised')
    if settlement is not None:
        gross, fee, net = settlement
        if expectations.get('netEqualsMinimum'):
            require(net == request['minAmountOut'], 'exact minimum boundary was not exercised')
        condition = expectations.get('feeCondition')
        if condition == 'zero':
            require(fee_bps > 0 and gross > 0 and fee == 0, 'fee rounding boundary was not exercised')
        elif condition == 'positive':
            require(fee > 0, 'positive fee boundary was not exercised')


def clean_env():
    return {k: v for k, v in os.environ.items() if not (
        k.upper().startswith(('FOUNDRY_', 'DAPP_', 'ETH_', 'CAST_', 'ANVIL_', 'BROADCAST_', 'DEPLOY_', 'AWS_'))
        or k.upper().endswith(('_PRIVATE_KEY', '_PRIVATE_KEYS'))
        or k in ('BASH_ENV', 'ENV', 'NETWORK', 'PROFILE', 'GAS_FORK_BLOCK'))}


def json_rpc(url, method, params):
    request = urllib.request.Request(url, json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method,
                                                     'params': params}).encode(),
                                     {'Content-Type': 'application/json'})
    # Never follow redirects for JSON-RPC, particularly for local transaction submission.
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with opener.open(request, timeout=45) as response:
        result = json.load(response)
    if 'error' in result:
        raise RuntimeError('RPC ' + method + ': ' + json.dumps(result['error']))
    return result['result']


def validate_scenarios(config, selection):
    require(config.get('schemaVersion') == 1, 'unsupported scenario schema')
    cases = config['scenarios']
    ids = [c['id'] for c in cases]
    require(bool(ids) and len(set(ids)) == len(ids), 'empty or duplicate scenario IDs')
    require(all(re.fullmatch(r'[a-z][a-z0-9-]*', i) for i in ids), 'invalid scenario ID')
    for c in cases:
        require(c['recipe'] in config['recipes'] and 0 < int(c['amountIn']) < 2**256, 'invalid recipe or amount')
        require(c['mutation'] in set(ERRORS) | {None, 'fee', 'sequence', 'minimum_exact', 'deadline_equal', 'child_oog_optional', 'baseline_uncapped', 'route_corruption', 'authorization', 'upgrade', 'delay', 'safe'}, 'unknown mutation')
        require(type(c['nativeIn']) is bool and type(c['nativeOut']) is bool, 'invalid native flags')
        if 'feeBps' in c:
            require(type(c['feeBps']) is int and 1 <= c['feeBps'] <= 9999
                    and c['mutation'] in ('fee', 'minimum_exact', 'minimum_one_above'), 'invalid fee boundary scenario')
        require(c.get('feeCondition') in (None, 'zero', 'positive'), 'unknown fee condition')
        if c.get('feeCondition') is not None:
            require('feeBps' in c and c['mutation'] == 'fee', 'fee condition needs a governed fee success scenario')
        failures = c.get('expectedQuoteFailures', [])
        require(isinstance(failures, list) and all(isinstance(n, str) for n in failures)
                and len(failures) == len(set(failures)), 'invalid expected quote failures')
        if failures:
            instructions = config['recipes'][c['recipe']]['instructions']
            require(len(instructions) == 1 and set(failures) <= set(candidates(instructions[0])[1:]),
                    'expected quote failures must be optional candidates of one JIT hop')
        condition = c.get('expectedJitCondition')
        require(condition in (None, 'tie', 'threshold-blocked', 'threshold-met'), 'unknown JIT condition')
        if condition is not None:
            instructions = config['recipes'][c['recipe']]['instructions']
            require(c['mutation'] is None and len(instructions) == 1 and len(candidates(instructions[0])) > 1,
                    'JIT condition requires one successful multi-candidate hop')
        require(type(c.get('sequentialJit', False)) is bool, 'invalid sequential JIT flag')
        if c.get('sequentialJit'):
            linear_recipe(config['recipes'][c['recipe']])
            require(not c['nativeIn'] and not c['nativeOut'] and c['mutation'] in (None, 'winner_failure'),
                    'sequential JIT requires ERC20 boundaries and the zero-fee baseline')
        require((c['mutation'] == 'route_corruption') == ('corruption' in c), 'missing or unexpected route corruption')
        if c['mutation'] == 'route_corruption':
            require(c['corruption'] in malformed.KINDS, 'unknown route corruption')
        require((c['mutation'] == 'safe') == ('safe' in c), 'missing or unexpected Safe kind')
        if c['mutation'] == 'safe':
            require(c['safe'] in safe.KINDS and not c['nativeIn'] and not c['nativeOut'], 'invalid Safe scenario')
        require((c['mutation'] == 'delay') == ('delay' in c), 'missing or unexpected delay kind')
        if c['mutation'] == 'delay':
            require(c['delay'] in delay.KINDS and not c['nativeIn'] and not c['nativeOut'], 'invalid delay scenario')
        require((c['mutation'] == 'upgrade') == ('upgrade' in c), 'missing or unexpected upgrade kind')
        if c['mutation'] == 'upgrade':
            require(c['upgrade'] in upgrades.KINDS and not c['nativeIn'] and not c['nativeOut'], 'invalid upgrade scenario')
        require((c['mutation'] == 'authorization') == ('authorization' in c), 'missing or unexpected authorization kind')
        if c['mutation'] == 'authorization':
            require(c['authorization'] in authorization.LABELS, 'unknown authorization kind')
        if c['mutation'] in ('quote_gas', 'gas_adjacent'):
            gas = c.get('quoteGas', {})
            choices = candidates(config['recipes'][c['recipe']]['instructions'][0])
            require(type(gas.get('gasLimit')) is int and 100000 <= gas['gasLimit'] < 29000000
                    and isinstance(gas.get('quoted'), list) and len(gas['quoted']) < len(choices)
                    and gas['quoted'] == choices[:len(gas['quoted'])], 'invalid quote gas prefix scenario')
        else:
            require('quoteGas' not in c, 'quote gas witness requires rejection scenario')
        if c['mutation'] in ('child_oog_baseline', 'child_oog_optional'):
            spec = c.get('childOog', {})
            require(spec.get('adapter') in ('gasStatic', 'gasMutable') and type(spec.get('optional')) is bool
                    and spec['optional'] == (c['mutation'] == 'child_oog_optional'), 'invalid child OOG scenario')
            instructions = config['recipes'][c['recipe']]['instructions']
            require(len(instructions) == 1 and candidates(instructions[0]) ==
                    (['moeClassic'] if spec['optional'] else []) + [spec['adapter']]
                    and not c['nativeIn'] and not c['nativeOut'], 'invalid child OOG route')
        else:
            require('childOog' not in c, 'unexpected child OOG witness')
        if c['mutation'] == 'baseline_uncapped':
            spec = c.get('uncappedBaseline', {})
            instructions = config['recipes'][c['recipe']]['instructions']
            require(set(spec) == {'transactionGas'} and type(spec['transactionGas']) is int
                    and 100000 <= spec['transactionGas'] < 29000000 and len(instructions) == 1
                    and instructions[0].get('jit') and len(candidates(instructions[0])) == 1
                    and not c['nativeIn'] and not c['nativeOut'], 'invalid uncapped baseline scenario')
        else:
            require('uncappedBaseline' not in c, 'unexpected uncapped baseline witness')
        boundary = c.get('resourceBoundary')
        if boundary is not None:
            require(isinstance(boundary, dict) and boundary.get('dimension') in resources.GETTERS
                    and type(boundary.get('value')) is int and boundary['value'] >= 0
                    and type(boundary.get('limit')) is int and boundary['limit'] > 0,
                    'invalid resource boundary')
            require(not c['nativeIn'] and not c['nativeOut'] and c['mutation'] in
                    (None, 'resource_limit', 'resource_malformed'), 'invalid resource boundary scenario')
            require((c['mutation'] == 'resource_limit') == (boundary['value'] > boundary['limit']),
                    'resource rejection does not exceed limit')
            require((c['mutation'] == 'resource_malformed') == (
                    boundary['dimension'] == 'instructions' and boundary['value'] == 0 or
                    boundary['dimension'] == 'merge' and boundary['value'] < 2), 'invalid malformed boundary')
            require('rejectedRecipe' not in c or c['rejectedRecipe'] in config['recipes'], 'unknown rejected recipe')
        else:
            require(c['mutation'] not in ('resource_limit', 'resource_malformed'), 'missing resource boundary')
        if c['mutation'] == 'winner_failure':
            require(c.get('sequentialJit') is True, 'winner failure requires sequential oracle')
    require(selection is None or selection in ids, 'unknown scenario: ' + str(selection))
    return [c for c in cases if selection is None or c['id'] == selection]


class Runner:
    def __init__(self, selection=None, governance_profile="mantle-mainnet"):
        require(governance_profile in ("mantle-mainnet", "mantle-sepolia"), "invalid governance profile")
        self.governance_profile = governance_profile
        self.selection = selection
        self.upstream = os.environ.get('MANTLE_RPC_URL', 'https://rpc.mantle.xyz')
        self.env = clean_env()
        self.env['FOUNDRY_PROFILE'] = 'production'
        run_id = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + uuid.uuid4().hex[:8]
        self.out = ROOT / 'deployments/e2e' / run_id
        self.out.mkdir(parents=True)
        self.report = {'schemaVersion': 1, 'runId': run_id, 'status': 'running',
                       'selection': selection or 'all', 'completeSuite': selection is None,
                       'fork': {},
                       'scope': 'Local deployment-to-settlement; baseline test role wallets plus explicit official Safe scenarios; no off-chain compiler validation.',
                       'stages': [], 'scenarios': [], 'transactions': []}
        self.node = None
        self.temp = None
        self.group = 'setup'
        self.counter = 0
        self.save()

    def redact(self, text):
        text = str(text).replace(self.upstream, '<archive-rpc>').replace(DEV_KEY, '<public-test-key>')
        return re.sub(r'https?://[^\s"<>]+', '<rpc-url>', text)

    def save(self):
        (self.out / 'report.json').write_text(json.dumps(self.report, indent=2) + '\n')
        (self.out.parent / 'latest.json').write_text(json.dumps({'runId': self.report['runId'],
            'status': self.report['status'], 'report': str((self.out / 'report.json').relative_to(ROOT))}, indent=2) + '\n')

    def command(self, label, args, cwd=None):
        proc = subprocess.Popen(args, cwd=cwd or self.work, env=self.env, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, start_new_session=True)
        try:
            stdout, stderr = proc.communicate(timeout=900)
        except BaseException:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            stdout, stderr = proc.communicate()
            (self.out / (label + '-interrupted.log')).write_text(self.redact(stdout + stderr))
            raise
        self.counter += 1
        if proc.returncode or label not in ('abi', 'hash', 'constructor'):
            (self.out / f'{self.counter:04d}-{label}.log').write_text(self.redact(stdout + stderr))
        require(proc.returncode == 0, label + ' failed; inspect its command log')
        return stdout.strip()

    def stage(self, name, action):
        r = {'name': name, 'status': 'running'}
        self.report['stages'].append(r)
        self.save()
        print(name, flush=True)
        start = time.monotonic()
        action()
        r.update(status='passed', seconds=round(time.monotonic() - start, 3))
        self.save()

    def guard(self):
        require(self.node is not None and self.node.poll() is None, 'owned Anvil process is not running')
        require(self.rpc_url == f'http://127.0.0.1:{self.port}', 'transaction RPC must be the owned loopback endpoint')

    def rpc(self, method, params=None):
        self.guard()
        return json_rpc(self.rpc_url, method, params or [])

    @lru_cache(maxsize=4096)
    def abi(self, signature, *args):
        return self.command('abi', ['cast', 'calldata', signature, *map(str, args)])

    @lru_cache(maxsize=4096)
    def hash(self, data):
        return self.command('hash', ['cast', 'keccak', data])

    def view(self, target, signature, *args):
        return self.rpc('eth_call', [{'to': target, 'data': self.abi(signature, *args)}, 'latest'])

    def number(self, target, signature, *args):
        return words(self.view(target, signature, *args))[0]

    def send(self, sender, target=None, data='0x', value=0, expected=True, label='transaction', gas_limit=29_000_000):
        self.guard()
        require(type(gas_limit) is int and 21000 <= gas_limit <= 29_000_000, 'invalid transaction gas limit')
        tx = {'from': sender, 'data': data, 'value': hex(value), 'gas': hex(gas_limit),
              'gasPrice': hex(max(10**9, int(self.rpc('eth_gasPrice'), 16)))}
        if target:
            tx['to'] = target
        before_nonce = int(self.rpc('eth_getTransactionCount', [sender, 'latest']), 16)
        txhash = self.rpc('eth_sendTransaction', [tx])
        receipt = None
        for _ in range(100):
            receipt = self.rpc('eth_getTransactionReceipt', [txhash])
            if receipt:
                break
            time.sleep(0.1)
        require(receipt is not None, 'transaction receipt timed out')
        require(receipt['transactionHash'] == txhash and int(receipt['status'], 16) in (0, 1),
                'receipt identity or status mismatch')
        block = self.rpc('eth_getBlockByNumber', [receipt['blockNumber'], False])
        index = int(receipt['transactionIndex'], 16)
        require(block['hash'] == receipt['blockHash'] and block['number'] == receipt['blockNumber']
                and 0 <= index < len(block['transactions']) and block['transactions'][index] == txhash,
                'noncanonical receipt')
        mined = self.rpc('eth_getTransactionByHash', [txhash])
        target_address = address(target) if target is not None else None
        require(address(mined['from']) == address(sender) and mined['input'].lower() == data.lower()
                and (address(mined['to']) if mined['to'] is not None else None) == target_address
                and int(mined['value'], 16) == value and int(mined['chainId'], 16) == self.network['chainId']
                and int(mined['nonce'], 16) == before_nonce and mined['hash'] == txhash
                and int(mined['gas'], 16) == gas_limit,
                'transaction identity mismatch')
        require(mined['blockHash'] == receipt['blockHash'] and mined['blockNumber'] == receipt['blockNumber']
                and mined['transactionIndex'] == receipt['transactionIndex']
                and address(receipt['from']) == address(sender)
                and (address(receipt['to']) if receipt['to'] is not None else None) == target_address,
                'receipt/transaction metadata mismatch')
        require(int(self.rpc('eth_getTransactionCount', [sender, 'latest']), 16) == before_nonce + 1, 'nonce did not advance')
        entry = {'scenario': self.group, 'label': label, 'request': tx, 'receipt': receipt,
                 'transaction': mined, 'canonicalBlockHash': block['hash']}
        if int(receipt['status'], 16) == 0:
            entry['trace'] = self.rpc('debug_traceTransaction', [txhash, {'tracer': 'callTracer'}])
        self.report['transactions'].append(entry)
        self.save()
        require(bool(int(receipt['status'], 16)) == expected, label + ': unexpected mined transaction status')
        return receipt, entry.get('trace', {})

    def wallet(self, wallet, owners, target, data, label):
        for owner in owners:
            self.send(owner, wallet, self.abi('approve(address,bytes)', target, data), label=label + '-approve')
        return self.send(owners[0], wallet, self.abi('execute(address,bytes)', target, data), label=label)[0]

    def governance(self, target, data, label):
        salt = self.hash('0x' + label.encode().hex())
        args = (target, 0, data, ZERO, salt)
        schedule = self.abi('schedule(address,uint256,bytes,bytes32,bytes32,uint256)', *args, int(self.base_envs['GOVERNANCE_DELAY_SECONDS']))
        self.wallet(self.gov, self.gov_owners, self.timelock, schedule, label + '-schedule')
        self.rpc('evm_increaseTime', [int(self.base_envs['GOVERNANCE_DELAY_SECONDS']) + 1])
        self.rpc('evm_mine')
        return self.wallet(self.gov, self.gov_owners, self.timelock,
                           self.abi('execute(address,uint256,bytes,bytes32,bytes32)', *args), label + '-execute')

    def task(self, name, broadcast=False):
        self.guard()
        self.profile['network']['rpcUrl'] = self.rpc_url
        profile = self.work / 'deploy-config/mantle-mainnet/local-e2e.yaml'
        # JSON is valid YAML, with exact quoted scalars for addresses and large integers.
        profile.write_text(json.dumps(self.profile, indent=2))
        args = ['task', name, 'NETWORK=mantle-mainnet', 'PROFILE=local-e2e']
        if broadcast:
            args += ['--', '--broadcast', '--slow', '--non-interactive']
        output = self.command(name, args)
        if broadcast:
            for f in (self.work / 'broadcast').glob('*/5000/run-latest.json'):
                parsed = json.loads(f.read_text())
                for r in parsed.get('receipts', []):
                    txhash = r['transactionHash']
                    if txhash in self.deployment_hashes:
                        continue
                    actual = self.rpc('eth_getTransactionReceipt', [txhash])
                    require(actual is not None and int(actual['status'], 16) == 1, 'deployment receipt missing or failed')
                    canonical = self.rpc('eth_getBlockByNumber', [actual['blockNumber'], False])
                    require(canonical['hash'] == actual['blockHash'], 'deployment block mismatch')
                    self.deployment_hashes.add(txhash)
                    self.report['transactions'].append({'scenario': 'deployment', 'label': name, 'receipt': actual,
                        'transaction': self.rpc('eth_getTransactionByHash', [txhash])})
            self.save()
        return output

    def manifest(self, pattern):
        paths = list((self.work / 'deployments').glob(pattern))
        require(len(paths) == 1, 'expected one manifest: ' + pattern)
        return paths[0], json.loads(paths[0].read_text())

    def artifact(self, source, name):
        return json.loads((self.work / 'out-production' / source / (name + '.json')).read_text())

    def create(self, source, name, signature, *args):
        artifact = self.artifact(source, name)
        constructor = self.command('constructor', ['cast', 'abi-encode', signature, *map(str, args)])
        data = artifact['bytecode']['object'] + constructor[2:]
        receipt, _ = self.send(self.accounts[0], data=data, label='deploy-' + name)
        return address(receipt['contractAddress'])

    def prepare_environment(self):
        require(not (ROOT / '.env').exists() and not (ROOT / '.env').is_symlink(), 'project .env is not allowed for E2E acceptance')
        self.network = json.loads((ROOT / 'test/e2e/mantle.json').read_text())
        self.config = json.loads((ROOT / 'test/e2e/scenarios.json').read_text())
        self.report['fork'] = {k: self.network[k] for k in ('chainId', 'block', 'blockHash')}
        for tool in ['forge', 'cast', 'anvil', 'task', 'yq', 'git']:
            require(shutil.which(tool) is not None, 'missing tool: ' + tool)
        self.cases = validate_scenarios(self.config, self.selection)
        self.report['expectedScenarioCount'] = len(self.cases)
        for recipe in self.config['recipes'].values():
            encode(recipe, self.network['tokens'], dict(self.network['adapters'], **self.network.get('testAdapters', {})))
        self.command('gas-profile', ['python3', 'tools/gas-report.py', 'check'], ROOT)
        profile = json.loads(self.command('profile', ['yq', '-o=json', '.', 'deploy-config/mantle-mainnet/default.yaml'], ROOT))
        delay_path = 'deploy-config/' + self.governance_profile + '/default.yaml'
        delay_profile = json.loads(self.command('delay-profile', ['yq', '-o=json', '.', delay_path], ROOT))
        profile['envs']['GOVERNANCE_DELAY_SECONDS'] = delay_profile['envs']['GOVERNANCE_DELAY_SECONDS']
        self.report['governanceProfile'] = {'path': delay_path, 'delaySeconds': int(profile['envs']['GOVERNANCE_DELAY_SECONDS']),
            'scope': 'Only governance delay is selected; all pools, chain ID and other budgets remain the Mantle mainnet fork profile.'}
        self.report['source'] = {'commit': self.command('commit', ['git', 'rev-parse', 'HEAD'], ROOT),
                                 'status': self.command('status', ['git', 'status', '--short'], ROOT)}
        self.source_hashes = {}
        self.temp = tempfile.TemporaryDirectory(prefix='mantle-e2e-')
        self.work = Path(self.temp.name)
        for name in ['src', 'script', 'tools', 'deploy-config']:
            shutil.copytree(ROOT / name, self.work / name, ignore=shutil.ignore_patterns('__pycache__', 'local-*.yaml'))
        shutil.copytree(ROOT / 'test/e2e', self.work / 'test/e2e', ignore=shutil.ignore_patterns('__pycache__'))
        for name in ['foundry.toml', 'foundry.lock', 'remappings.txt', 'Taskfile.yaml']:
            shutil.copyfile(ROOT / name, self.work / name)
        (self.work / 'lib').symlink_to(ROOT / 'lib', target_is_directory=True)
        (self.work / 'deployments').mkdir()
        for parent in ['src', 'script', 'tools', 'test/e2e', 'deploy-config']:
            for path in (self.work / parent).rglob('*'):
                if path.is_file():
                    self.source_hashes[str(path.relative_to(self.work))] = hashlib.sha256(path.read_bytes()).hexdigest()
        for name in ['foundry.toml', 'foundry.lock', 'remappings.txt', 'Taskfile.yaml']:
            self.source_hashes[name] = hashlib.sha256((self.work / name).read_bytes()).hexdigest()
        self.report['source']['fileHashes'] = self.source_hashes
        self.base_envs = {k: str(v) for k, v in profile['envs'].items() if k.startswith('ROUTER_') and 'MANIFEST' not in k}
        self.base_envs.update({k: str(v) for k, v in profile['envs'].items() if k.endswith('_QUOTE_GAS')})
        self.base_envs['GOVERNANCE_DELAY_SECONDS'] = str(profile['envs']['GOVERNANCE_DELAY_SECONDS'])
        self.report['releaseParameters'] = self.base_envs.copy()
        self.command('build', ['forge', 'build', '--offline'])
        for tool in ['forge', 'anvil', 'cast']:
            self.report.setdefault('toolVersions', {})[tool] = self.command('version', [tool, '--version'])

    def start_node(self):
        require(int(json_rpc(self.upstream, 'eth_chainId', []), 16) == self.network['chainId'], 'archive RPC chain mismatch')
        block = json_rpc(self.upstream, 'eth_getBlockByNumber', [hex(self.network['block']), False])
        require(block and block['hash'].lower() == self.network['blockHash'], 'archive RPC block mismatch')
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            self.port = sock.getsockname()[1]
        self.rpc_url = f'http://127.0.0.1:{self.port}'
        self.node_log = (self.work / 'anvil.log').open('w')
        self.node = subprocess.Popen(['anvil', '--host', '127.0.0.1', '--port', str(self.port),
            '--fork-url', self.upstream, '--fork-block-number', str(self.network['block']),
            '--chain-id', str(self.network['chainId']), '--hardfork', 'prague', '--accounts', '12',
            '--balance', '1000000', '--mnemonic', MNEMONIC, '--gas-limit', '30000000'],
            env=self.env, stdout=self.node_log, stderr=subprocess.STDOUT)
        for _ in range(300):
            require(self.node.poll() is None, 'Anvil exited during startup')
            try:
                if 'anvil' in self.rpc('web3_clientVersion').lower():
                    break
            except (OSError, RuntimeError):
                time.sleep(0.1)
        require('anvil' in self.rpc('web3_clientVersion').lower(), 'expected owned Anvil')
        require(int(self.rpc('eth_chainId'), 16) == 5000, 'local fork chain mismatch')
        require(self.rpc('eth_getBlockByNumber', [hex(self.network['block']), False])['hash'] == self.network['blockHash'], 'local fork block mismatch')
        self.accounts = [address(a) for a in self.rpc('eth_accounts')]
        self.gov_owners, self.op_owners = self.accounts[1:3], self.accounts[3:5]
        self.guardian, self.registry_guardian, self.treasury = self.accounts[5:8]
        self.user, self.recipient, self.other = self.accounts[8:11]
        self.tokens = {k: address(v) for k, v in self.network['tokens'].items()}
        self.deployment_hashes = set()

    def deploy(self):
        self.gov = self.create('RoleWallet.sol', 'E2ERoleWallet', 'constructor(address,address)', *self.gov_owners)
        self.operator = self.create('RoleWallet.sol', 'E2ERoleWallet', 'constructor(address,address)', *self.op_owners)
        envs = dict(self.base_envs, GOVERNANCE_MULTISIG=self.gov, OPERATOR_MULTISIG=self.operator,
                    GUARDIAN=self.guardian, ADAPTER_REGISTRY_GUARDIAN=self.registry_guardian,
                    WRAPPED_NATIVE=self.tokens['WMNT'], FEE_RECIPIENT=self.treasury)
        for name, a in self.network['adapters'].items():
            envs['ADAPTER_' + a['env'] + '_FACTORY'] = a['factory']
            envs['ADAPTER_' + a['env'] + '_REVISION'] = self.hash('0x' + ('e2e-v1:' + name).encode().hex())
        self.profile = {'network': {'name': 'mantle-mainnet', 'chainId': 5000, 'rpcUrl': self.rpc_url},
                        'wallets': {'deployer': {'type': 'PRIVATE_KEY', 'privateKey': DEV_KEY, 'sender': self.accounts[0]}}, 'envs': envs}
        self.task('DeployGovernance', True)
        gov_path, gov = self.manifest('governance-*.json')
        self.timelock = address(gov['timelock'])
        gov_tx = next(t['receipt']['transactionHash'] for t in self.report['transactions']
                      if address(t['receipt'].get('contractAddress') or '0x' + '00' * 20) == self.timelock)
        envs.update(TIMELOCK=self.timelock, GOVERNANCE_MANIFEST=str(gov_path.relative_to(self.work)), GOVERNANCE_DEPLOYMENT_TX=gov_tx)
        self.task('VerifyGovernance')
        self.task('DeployAdapterRegistry', True)
        registry_path, registry = self.manifest('adapter-registry-*.json')
        self.registry = address(registry['registry'])
        envs['ADAPTER_REGISTRY'] = self.registry
        self.task('DeployAdapters', True)
        adapters_path, deployed = self.manifest('adapters-*.json')
        self.task('DeployRouter', True)
        router_path, router = self.manifest('router-*.json')
        self.router, self.engine = address(router['router']), address(router['engine'])
        self.report['governanceBinding'] = {
            'configuredDelay': int(self.base_envs['GOVERNANCE_DELAY_SECONDS']),
            'timelockDelay': self.number(self.timelock, 'getMinDelay()'),
            'routerFloor': self.number(self.router, 'MIN_GOVERNANCE_DELAY()'),
            'registryFloor': self.number(self.registry, 'MIN_GOVERNANCE_DELAY()'),
            'governanceManifestDelay': gov['minDelay'],
            'routerManifestDelay': router['governanceDelaySeconds'],
            'registryManifestDelay': registry['governanceDelaySeconds']}
        require(set(self.report['governanceBinding'].values()) == {int(self.base_envs['GOVERNANCE_DELAY_SECONDS'])},
                'YAML, manifests and deployed governance delays differ')
        envs.update(ROUTER_MANIFEST=str(router_path.relative_to(self.work)), REGISTRY_MANIFEST=str(registry_path.relative_to(self.work)), ADAPTERS_MANIFEST=str(adapters_path.relative_to(self.work)))
        self.task('PrepareBootstrapBatch')
        batch_path, batch = self.manifest('bootstrap-*.json')
        self.wallet(self.gov, self.gov_owners, self.timelock, batch['scheduleCalldata'], 'bootstrap-schedule')
        # Demonstrate the delay is enforced by a mined transaction, not a simulated caller.
        self.send(self.gov_owners[0], self.gov, self.abi('approve(address,bytes)', self.timelock, batch['executeCalldata']))
        self.send(self.gov_owners[1], self.gov, self.abi('approve(address,bytes)', self.timelock, batch['executeCalldata']))
        _, trace = self.send(self.gov_owners[0], self.gov, self.abi('execute(address,bytes)', self.timelock, batch['executeCalldata']), expected=False, label='bootstrap-too-early')
        selector = self.command('timelock-error', ['cast', 'sig', 'TimelockUnexpectedOperationState(bytes32,bytes32)'])
        require(trace.get('output', '').startswith(selector), 'early bootstrap failed for a reason other than the delay')
        require(self.number(self.registry, 'adapterCount()') == 0, 'early bootstrap changed registry')
        self.rpc('evm_increaseTime', [int(self.base_envs['GOVERNANCE_DELAY_SECONDS']) + 1]); self.rpc('evm_mine')
        envs['BOOTSTRAP_CHECK_FILE'] = str(batch_path.relative_to(self.work))
        self.task('PrepareBootstrapBatch')
        receipt, _ = self.send(self.gov_owners[0], self.gov, self.abi('execute(address,bytes)', self.timelock, batch['executeCalldata']), label='bootstrap-execute')
        envs.update(BOOTSTRAP_VERIFY_FILE=str(batch_path.relative_to(self.work)), BOOTSTRAP_EXECUTION_TX=receipt['transactionHash'])
        self.task('VerifyRouterDeployment')
        require(self.number(self.registry, 'adapterCount()') == 6, 'wrong adapter count')
        self.wallet(self.operator, self.op_owners, self.router, self.abi('setPaused(bool)', 'false'), 'activate')
        self.adapters = copy.deepcopy(self.network['adapters'])
        for name, a in self.adapters.items():
            a.update(executor=address(deployed[name]['executor']), quoter=address(deployed[name]['quoter']))
            x, y = self.tokens['WMNT'], self.tokens['USDT' if a['kind'] == 'lb' else 'USDC']
            if a['kind'] == 'classic':
                pool = words(self.view(a['factory'], 'getPair(address,address)', x, y))[0]
            elif a['kind'] == 'lb':
                pool = words(self.view(a['factory'], 'getLBPairInformation(address,address,uint256)', x, y, int(a['data'], 16)))[1]
            else:
                pool = words(self.view(a['factory'], 'getPool(address,address,uint24)', x, y, int(a['data'], 16)))[0]
            a['pool'] = address(pool)
            require(self.rpc('eth_getCode', [a['pool'], 'latest']) != '0x', 'missing canonical pool: ' + name)
        self.failure_control = self.create('FailureExecutor.sol', 'E2EFailureControl', 'constructor(address)', self.accounts[0])
        test_executor = self.create('FailureExecutor.sol', 'E2EFailingClassicExecutor', 'constructor(address,address)',
                                    self.adapters['moeClassic']['factory'], self.failure_control)
        revision = self.hash('0x' + b'e2e-only-post-swap-failure'.hex())
        self.governance(self.registry, self.abi('registerAdapter(address,address,uint8,uint32,bytes32)',
            test_executor, self.adapters['moeClassic']['quoter'], 1,
            self.base_envs['ADAPTER_MOE_CLASSIC_QUOTE_GAS'], revision), 'register-test-failure-executor')
        test_id = self.number(self.registry, 'adapterCount()')
        require(test_id == self.network['testAdapters']['failingClassic']['id'], 'wrong test-only adapter id')
        self.adapters['failingClassic'] = dict(self.adapters['moeClassic'], id=test_id, executor=test_executor)
        self.gas_control = self.create('FailureExecutor.sol', 'E2EFailureControl', 'constructor(address)', self.accounts[0])
        for name, mode in [('gasStatic', 1), ('gasMutable', 2)]:
            quoter = self.create('GasQuoter.sol', 'E2EGasQuoter', 'constructor(address,address)',
                                 self.gas_control, self.adapters['moeClassic']['quoter'])
            self.governance(self.registry, self.abi('registerAdapter(address,address,uint8,uint32,bytes32)',
                self.adapters['moeClassic']['executor'], quoter, mode, 100000,
                self.hash('0x' + ('e2e-only-child-oog:' + name).encode().hex())), 'register-test-' + name)
            adapter_id = self.number(self.registry, 'adapterCount()')
            require(adapter_id == self.network['testAdapters'][name]['id'], 'wrong gas fixture adapter id')
            self.adapters[name] = dict(self.adapters['moeClassic'], id=adapter_id, quoter=quoter,
                                       quoteMode=mode, quoteGasLimit=100000, testOnly=True)
        self.report['deployment'] = {'gasControl': self.gas_control, 'router': self.router, 'engine': self.engine, 'registry': self.registry,
            'timelock': self.timelock, 'governanceWallet': self.gov, 'operatorWallet': self.operator,
            'adapters': self.adapters, 'failureControl': self.failure_control,
            'testOnlyAdapter': {'id': test_id, 'name': 'failingClassic', 'revision': revision,
                               'scope': 'Controlled post-pool-swap failure, not a production protocol integration.'},
            'roleWalletScope': 'Test-only 2-of-2 contract; not a Safe signature test.'}
        for f in (self.work / 'deployments').glob('*.json'):
            shutil.copyfile(f, self.out / f.name)

    def fund(self):
        for user in [self.user, self.other]:
            self.send(user, self.tokens['WMNT'], self.abi('deposit()'), value=100 * 10**18, label='wrap-test-funds')
        for recipe_name in ['classic', 'lb']:
            case = {'recipe': recipe_name, 'amountIn': str(20 * 10**18), 'nativeIn': True, 'nativeOut': False}
            recipe, req, route = self.prepare(case, recipient=self.user)
            self.swap(recipe, req, route)
        for token in self.tokens.values():
            for target, amount in [(self.router, 17), (self.engine, 23)]:
                self.send(self.user, token, self.abi('transfer(address,uint256)', target, amount), label='seed-historical-dust')
        self.baseline_engine = self.engine

    def prepare(self, case, user=None, recipient=None):
        user, recipient = user or self.user, recipient or self.recipient
        recipe = self.config['recipes'][case['recipe']]
        route = encode(recipe, self.tokens, self.adapters)
        inputs = recipe['tokens'][recipe['slots'][0]]
        output = recipe['tokens'][recipe['slots'][recipe['instructions'][-1]['output']]]
        amount = int(case['amountIn'])
        req = {'payer': user, 'recipient': recipient, 'tokenIn': NATIVE if case['nativeIn'] else self.tokens[inputs],
               'tokenOut': NATIVE if case['nativeOut'] else self.tokens[output], 'amountIn': amount,
               'minAmountOut': 1, 'deadline': int(self.rpc('eth_getBlockByNumber', ['latest', False])['timestamp'], 16) + 7 * 86400,
               'feePolicyHash': self.view(self.router, 'currentFeePolicy(uint8)', 1),
               'executionVersion': self.view(self.router, 'executionVersion()')}
        if not case['nativeIn']:
            self.approve_exact(user, self.tokens[inputs], amount)
        simulated = words(self.rpc('eth_call', [{'from': user, 'to': self.router, 'data': self.swap_data(req, route),
                         'value': hex(amount if case['nativeIn'] else 0)}, 'latest']))
        require(len(simulated) == 12 and simulated[11] > 0, 'preparation did not produce a positive receipt')
        req['minAmountOut'] = max(1, simulated[11] * 9900 // 10000)
        req['simulatedNet'] = simulated[11]
        return recipe, req, route

    def approve_exact(self, user, token, amount):
        # A failed mined swap leaves its separate approval intact. Reset before regranting,
        # including for tokens that reject changing a nonzero allowance directly.
        if self.number(token, 'allowance(address,address)', user, self.router):
            self.send(user, token, self.abi('approve(address,uint256)', self.router, 0), label='reset-input-approval')
        if amount:
            self.send(user, token, self.abi('approve(address,uint256)', self.router, amount), label='approve-exact-input')
        require(self.number(token, 'allowance(address,address)', user, self.router) == amount,
                'input approval is not exact')

    def swap_data(self, req, route):
        fields = [req[k] for k in ('tokenIn', 'tokenOut', 'amountIn', 'minAmountOut', 'recipient', 'deadline', 'feePolicyHash', 'executionVersion')]
        return self.abi(SWAP, '(' + ','.join(map(str, fields)) + ')', route)

    def snapshot(self, req):
        engines = {self.engine, getattr(self, 'baseline_engine', self.engine)}
        holders = set([req['payer'], req['recipient'], self.user, self.other, self.recipient, self.treasury, self.router]) | engines
        holders.update(a['pool'] for a in self.adapters.values())
        balances = {(t, h): self.number(t, 'balanceOf(address)', h) for t in self.tokens.values() for h in sorted(holders)}
        native = {h: int(self.rpc('eth_getBalance', [h, 'latest']), 16) for h in set([req['payer'], req['recipient'], self.user, self.other, self.recipient, self.router, self.treasury]) | engines}
        approvals = {(t, u, self.router) for t in self.tokens.values() for u in [self.user, self.other, req['payer']]}
        for token in self.tokens.values():
            approvals.update((token, engine, a['pool']) for engine in engines for a in self.adapters.values())
        allowances = {a: self.number(a[0], 'allowance(address,address)', a[1], a[2]) for a in sorted(approvals)}
        pools = {}
        for a in self.adapters.values():
            sig = 'getReserves()' if a['kind'] != 'v3' else 'slot0()'
            pools[a['pool']] = self.view(a['pool'], sig)
        return balances, native, allowances, pools

    @staticmethod
    def state_json(state):
        balances, native, allowances, pools = state
        return {'tokenBalances': [{'token': t, 'holder': h, 'balance': str(v)} for (t, h), v in sorted(balances.items())],
                'nativeBalances': {h: str(v) for h, v in native.items()},
                'allowances': [{'token': t, 'owner': o, 'spender': s, 'amount': str(v)} for (t, o, s), v in sorted(allowances.items())],
                'poolState': pools}

    def sequential_oracle(self, recipe, req):
        linear_recipe(recipe)
        require(words(self.view(self.router, 'getFeePolicy(bytes32)', req['feePolicyHash']))[1] == 0,
                'sequential oracle requires a zero-fee policy')
        before = self.snapshot(req)
        before_block = self.rpc('eth_getBlockByNumber', ['latest', False])
        before_nonce = self.rpc('eth_getTransactionCount', [req['payer'], 'latest'])
        checkpoint = self.rpc('evm_snapshot')
        tx_start = len(self.report['transactions'])
        swap_start = len(self.report.get('swaps', []))
        records = []
        amount = req['amountIn']
        branch = {'scenario': self.group, 'status': 'running', 'rows': records,
                  'baseBlockHash': before_block['hash'], 'baseBlockNumber': before_block['number']}
        try:
            for i, ins in enumerate(recipe['instructions']):
                input_name = recipe['tokens'][recipe['slots'][ins['input']]]
                output_name = recipe['tokens'][recipe['slots'][ins['output']]]
                observations = []
                for name in candidates(ins):
                    a = self.adapters[name]
                    try:
                        quoted = self.number(a['quoter'], 'quoteExactIn(address,address,uint256,bytes)',
                            self.tokens[input_name], self.tokens[output_name], amount, '0x' + a['data'])
                    except RuntimeError as error:
                        if 'execution reverted' not in str(error).lower():
                            raise
                        quoted = None
                    observations.append({'adapter': name, 'amountOut': str(quoted) if quoted is not None else None})
                best = winner([int(q['amountOut']) if q['amountOut'] is not None else None for q in observations],
                              ins.get('threshold', 0))
                name = candidates(ins)[best]
                fixed = {'tokens': [input_name, output_name], 'slots': [0, 1],
                         'instructions': [{'input': 0, 'output': 1, 'adapter': name}]}
                self.approve_exact(req['payer'], self.tokens[input_name], amount)
                reference_req = dict(req, tokenIn=self.tokens[input_name], tokenOut=self.tokens[output_name],
                                     amountIn=amount, minAmountOut=0, recipient=req['payer'])
                receipt = self.swap(fixed, reference_req, encode(fixed, self.tokens, self.adapters))
                self.report['swaps'][-1]['referenceRecipe'] = copy.deepcopy(fixed)
                events = [words(l['data']) for l in receipt['logs'] if l['address'].lower() == self.engine
                          and l['topics'][0] == self.hash('HopExecuted(uint16,uint8,uint16,uint256,uint256)')]
                require(len(events) == 1, 'sequential fixed reference must execute exactly one hop')
                records.append({'instruction': i, 'amountIn': str(amount), 'amountOut': str(events[0][4]),
                    'tokenIn': self.tokens[input_name], 'tokenOut': self.tokens[output_name], 'quotes': observations,
                    'winner': best, 'adapterId': self.adapters[name]['id'], 'referenceTransaction': receipt['transactionHash'],
                    'referenceBlock': receipt['blockNumber'], 'recipe': fixed})
                amount = events[0][4]
            verify_oracle(recipe, req['amountIn'], None, records, self.adapters, self.tokens)
            branch['status'] = 'passed'
        finally:
            branch['transactions'] = self.report['transactions'][tx_start:]
            branch['swaps'] = self.report.get('swaps', [])[swap_start:]
            del self.report['transactions'][tx_start:]
            if 'swaps' in self.report:
                del self.report['swaps'][swap_start:]
            self.report.setdefault('referenceBranches', []).append(branch)
            require(self.rpc('evm_revert', [checkpoint]), 'sequential reference snapshot restore failed')
            require(self.snapshot(req) == before and self.rpc('eth_getTransactionCount', [req['payer'], 'latest']) == before_nonce
                    and self.rpc('eth_getBlockByNumber', ['latest', False])['hash'] == before_block['hash'],
                    'sequential reference did not restore starting state')
            branch['restored'] = True
            self.save()
        return records

    def swap(self, recipe, req, route, expected_error=None, expected_error_args=None, expected_quote_failures=None,
             expected_jit_condition=None, expectations=None, sequential=None, failed_calls=None):
        expectations = expectations or {}
        require(not expected_error or not (expectations.get('feeCondition') or expectations.get('netEqualsMinimum')),
                'settlement conditions require a success path')
        boundary = expectations.get('resourceBoundary')
        if boundary is not None:
            resources.verify(route, boundary, self.number(self.engine, resources.GETTERS[boundary['dimension']]))
        if expectations.get('corruption'):
            original = encode(recipe, self.tokens, self.adapters)
            bad, error, args = malformed.corrupt(original, expectations['corruption'])
            require(route == bad and expected_error == error and expected_error_args == args,
                    'route corruption witness mismatch')
        if expectations.get('gasAdjacent'):
            witness = expectations['gasAdjacent']
            quote_gas.adjacent(witness, req.get('transactionGas'), bool(expected_error))
            require(witness['call']['data'] == self.swap_data(req, route)
                    and witness['call']['from'] == req['payer'] and witness['call']['to'] == self.router
                    and witness['call']['value'] == hex(transaction_value(req)), 'gas threshold request binding mismatch')
        before = self.snapshot(req)
        if sequential is not None:
            verify_oracle(recipe, req['amountIn'], None, sequential, self.adapters, self.tokens)
        policy = words(self.view(self.router, 'getFeePolicy(bytes32)', req['feePolicyHash']))
        best = None
        quote_results = []
        require(expected_jit_condition is None or (expected_error is None and len(recipe['instructions']) == 1
                and len(candidates(recipe['instructions'][0])) > 1), 'JIT condition requires a quoted success path')
        if not expected_error and not expectations.get('childOog') and len(recipe['instructions']) == 1 and len(candidates(recipe['instructions'][0])) > 1:
            ins = recipe['instructions'][0]; quotes = []
            for name in candidates(ins):
                a = self.adapters[name]
                try:
                    q = self.number(a['quoter'], 'quoteExactIn(address,address,uint256,bytes)',
                        self.tokens[recipe['tokens'][recipe['slots'][ins['input']]]],
                        self.tokens[recipe['tokens'][recipe['slots'][ins['output']]]],
                        req['amountIn'], '0x' + a['data'])
                except RuntimeError as error:
                    if 'execution reverted' not in str(error).lower():
                        raise
                    q = None
                quotes.append(q)
                quote_results.append({'adapter': name, 'amountOut': str(q) if q is not None else None})
            require(quotes[0] is not None, 'JIT oracle baseline failed')
            if expected_quote_failures is not None:
                require({r['adapter'] for r in quote_results if r['amountOut'] is None} == set(expected_quote_failures),
                        'optional quote failures differ from the scenario expectation')
            best = 0
            for i, q in enumerate(quotes[1:], 1):
                if q is not None and q > quotes[best] and q * 10000 >= quotes[0] * (10000 + ins.get('threshold', 0)):
                    best = i
            verify_jit_condition(expected_jit_condition, quotes, ins.get('threshold', 0), best)
        receipt, trace = self.send(req['payer'], self.router, self.swap_data(req, route),
            transaction_value(req), expected=expected_error is None, label='swap', gas_limit=req.get('transactionGas', 29_000_000))
        if boundary is not None and boundary['dimension'] == 'candidates' and expected_error is None:
            trace = self.rpc('debug_traceTransaction', [receipt['transactionHash'], {'tracer': 'callTracer'}])
            self.report['transactions'][-1]['trace'] = trace
            ins = recipe['instructions'][0]
            expected_calls = []
            for name in candidates(ins):
                a = self.adapters[name]
                expected_calls.append((a['quoter'], self.abi('quoteExactIn(address,address,uint256,bytes)',
                    req['tokenIn'], req['tokenOut'], req['amountIn'], '0x' + a['data'])))
            selector = expected_calls[0][1][:10]
            calls = [n for n in flatten(trace) if n.get('to', '').lower() in
                     {a['quoter'] for a in self.adapters.values()} and n.get('input', '').startswith(selector)]
            require([(n['to'].lower(), n['input']) for n in calls] == expected_calls
                    and all(not n.get('error') and len(words(n.get('output', '0x'))) == 1
                            and words(n['output'])[0] > 0 for n in calls),
                    'resource candidate quote trace incomplete or failed')
        uncapped = expectations.get('uncappedBaseline')
        if uncapped:
            require(expected_error is None and req.get('transactionGas') == uncapped['transactionGas']
                    and uncapped['transactionGas'] < uncapped['quoteGasLimit'], 'uncapped baseline budget was not exercised')
            trace = self.rpc('debug_traceTransaction', [receipt['transactionHash'], {'tracer': 'callTracer'}])
            self.report['transactions'][-1]['trace'] = trace
            quote_input = self.abi('quoteExactIn(address,address,uint256,bytes)', req['tokenIn'], req['tokenOut'],
                                   req['amountIn'], '0x' + self.adapters[uncapped['adapter']]['data'])
            quote_gas.uncapped_trace(trace, self.adapters[uncapped['adapter']]['quoter'], quote_input,
                                     uncapped['quoteGasLimit'])
        child = expectations.get('childOog')
        if child:
            if expected_error is None:
                trace = self.rpc('debug_traceTransaction', [receipt['transactionHash'], {'tracer': 'callTracer'}])
                self.report['transactions'][-1]['trace'] = trace
            inputs = [self.abi('quoteExactIn(address,address,uint256,bytes)', req['tokenIn'], req['tokenOut'],
                              req['amountIn'], '0x' + self.adapters[n]['data']) for n in candidates(recipe['instructions'][0])]
            swap_input = self.abi('swap(address,address,uint256,bytes)', req['tokenIn'], req['tokenOut'], req['amountIn'], '0x')
            quote_gas.child_trace(trace, child, self.adapters, inputs, swap_input, inputs[0][:10], swap_input[:10])
        timestamp = int(self.rpc('eth_getBlockByNumber', [receipt['blockNumber'], False])['timestamp'], 16)
        after = self.snapshot(req)
        result_record = {'scenario': self.group, 'request': copy.deepcopy(req), 'route': route,
                         'transactionHash': receipt['transactionHash'], 'expectedError': expected_error,
                         'quoteComparison': quote_results, 'jitCondition': expected_jit_condition,
                         'expectations': copy.deepcopy(expectations), 'minedTimestamp': timestamp,
                         'sequentialOracle': copy.deepcopy(sequential), 'failedExecutorCalls': copy.deepcopy(failed_calls),
                         'before': self.state_json(before), 'after': self.state_json(after), 'assertions': 'failed'}
        self.report.setdefault('swaps', []).append(result_record)
        verify_swap_expectations(expectations, req, policy[1], timestamp)
        txfee = int(receipt['gasUsed'], 16) * int(receipt['effectiveGasPrice'], 16)
        balances, native, allowances, pools = copy.deepcopy(before)
        native[req['payer']] -= txfee
        gas_witness = expectations.get('quoteGas')
        if gas_witness is not None:
            require(expected_error == 'InsufficientQuoteGas()' and req.get('transactionGas') == gas_witness['gasLimit'],
                    'gas budget boundary was not exercised')
            quote_signature = 'quoteExactIn(address,address,uint256,bytes)'
            prefix = [(self.adapters[n]['quoter'], self.abi(quote_signature, req['tokenIn'], req['tokenOut'],
                       req['amountIn'], '0x' + self.adapters[n]['data'])) for n in gas_witness['quoted']]
            resources.verify_quotes(trace, prefix, self.adapters, self.command('quote-selector', ['cast', 'sig', quote_signature]),
                                    self.command('swap-selector', ['cast', 'sig', 'swap(address,address,uint256,bytes)']))
        if expected_error:
            selector = self.command('error-selector', ['cast', 'sig', expected_error])
            expected_data = self.abi(expected_error, *expected_error_args) if expected_error_args is not None else None
            result_record.update(expectedRevertData=expected_data, actualRevertData=trace.get('output'))
            verify_revert(trace.get('output'), selector, expected_data)
            require(not receipt['logs'], 'reverted swap emitted logs')
            require(after == (balances, native, allowances, pools), 'failed swap did not roll back state (excluding transaction gas)')
            if failed_calls is not None:
                require(sequential is not None, 'failed dispatch requires a sequential quote witness')
                expected = []
                for row, ins in zip(sequential, recipe['instructions']):
                    a = self.adapters[candidates(ins)[row['winner']]]
                    expected.append({'executor': a['executor'], 'pool': a['pool'], 'input': self.abi(
                        'swap(address,address,uint256,bytes)', row['tokenIn'], row['tokenOut'], row['amountIn'], '0x'+a['data'])})
                require(failed_calls == expected, 'failed executor witness mismatch')
                quote_calls = []
                for row, ins in zip(sequential, recipe['instructions']):
                    if len(candidates(ins)) > 1 or ins.get('jit'):
                        for q in row['quotes']:
                            a = self.adapters[q['adapter']]
                            quote_calls.append({'quoter': a['quoter'], 'amountOut': q['amountOut'], 'input': self.abi(
                                'quoteExactIn(address,address,uint256,bytes)', row['tokenIn'], row['tokenOut'], row['amountIn'], '0x'+a['data'])})
                verify_failed_dispatch(trace, expected, self.adapters,
                    self.command('injected-selector', ['cast', 'sig', 'InjectedExecutionFailure()']),
                    self.command('pool-swap-selector', ['cast', 'sig', 'swap(uint256,uint256,address,bytes)']), quote_calls)
        else:
            settled_topic = self.hash(SETTLED)
            hop_topic = self.hash('HopExecuted(uint16,uint8,uint16,uint256,uint256)')
            events = [l for l in receipt['logs'] if address(l['address']) == self.router and l['topics'][0] == settled_topic]
            hops = [words(l['data']) for l in receipt['logs'] if address(l['address']) == self.engine and l['topics'][0] == hop_topic]
            require(len(events) == 1, 'missing or duplicated settlement')
            event = events[0]; result = words(event['data'])
            require(len(result) == 12 and len(event['topics']) == 4, 'invalid receipt event shape')
            route_hash = self.hash(route)
            require(event['topics'][1] == route_hash and address(int(event['topics'][2], 16)) == req['payer'] and address(int(event['topics'][3], 16)) == req['recipient'], 'indexed settlement identity mismatch')
            expected_prefix = [int(req['executionVersion'], 16), int(route_hash, 16), int(req['payer'], 16), int(req['recipient'], 16), int(req['tokenIn'], 16), int(req['tokenOut'], 16), req['amountIn'], int(req['feePolicyHash'], 16)]
            require(result[:8] == expected_prefix, 'settlement request identity mismatch')
            gross, deltas = account_hops(recipe, req['amountIn'], hops, self.adapters)
            if sequential is not None:
                verify_oracle(recipe, req['amountIn'], hops, sequential, self.adapters, self.tokens)
            output = self.tokens['WMNT'] if req['tokenOut'] == NATIVE else req['tokenOut']
            require(result[8] == int(output, 16) and gross == result[9], 'terminal gross mismatch')
            fee, net = gross * policy[1] // 10000, result[11]
            require(result[10] == fee and net == gross - fee and net >= req['minAmountOut'], 'fee/net mismatch')
            verify_swap_expectations(expectations, req, policy[1], timestamp, (gross, fee, net))
            if child:
                require(hops[0][1] == 0, 'child OOG winner was not baseline')
            if best is not None:
                require(hops[0][1] == best, 'JIT winner differs from independent quote comparison')
            if req['tokenIn'] == NATIVE:
                native[req['payer']] -= req['amountIn']
            else:
                balances[(req['tokenIn'], req['payer'])] -= req['amountIn']
                allowances[(req['tokenIn'], req['payer'], self.router)] -= req['amountIn']
            if req['tokenOut'] == NATIVE:
                native[req['recipient']] += net
            else:
                balances[(output, req['recipient'])] += net
            balances[(output, self.treasury)] += fee
            used_pools = set()
            for a, input_name, output_name, paid, received in deltas:
                used_pools.add(a['pool'])
                balances[(self.tokens[input_name], a['pool'])] += paid
                balances[(self.tokens[output_name], a['pool'])] -= received
            require(after[:3] == (balances, native, allowances), 'actual funds or allowances differ from independent accounting')
            require(all(after[3][pool] == state for pool, state in pools.items() if pool not in used_pools), 'an unused pool was changed')
        require(self.number(self.router, 'executionActive()') == 0, 'execution guard left active')
        result_record['assertions'] = 'passed'
        return receipt

    def fee_change(self, bps=25):
        require(type(bps) is int and 1 <= bps <= 9999, 'invalid governed fee rate')
        envs = self.profile['envs']
        envs.update(ROUTER_ADDRESS=self.router, FEE_BPS=str(bps), FEE_POLICY_SALT=self.hash('0x' + b'e2e-fee'.hex()))
        envs.pop('FEE_POLICY_CHECK_FILE', None)
        self.task('PrepareFeePolicyBatch')
        path, batch = self.manifest('fee-policy-*.json')
        self.wallet(self.gov, self.gov_owners, self.timelock, batch['scheduleCalldata'], 'fee-schedule')
        self.rpc('evm_increaseTime', [int(self.base_envs['GOVERNANCE_DELAY_SECONDS']) + 1]); self.rpc('evm_mine')
        envs['FEE_POLICY_CHECK_FILE'] = str(path.relative_to(self.work))
        self.task('PrepareFeePolicyBatch')
        receipt = self.wallet(self.gov, self.gov_owners, self.timelock, batch['executeCalldata'], 'fee-execute')
        envs.update(FEE_POLICY_VERIFY_FILE=str(path.relative_to(self.work)), FEE_POLICY_EXECUTION_TX=receipt['transactionHash'])
        self.task('VerifyFeePolicy')
        shutil.copyfile(path, self.out / (self.group + '-fee-policy.json'))

    def gas_boundary(self, req, route):
        """Search a fixed request and state; every rejected probe must be the gas guard."""
        selector = self.command('gas-error', ['cast', 'sig', 'InsufficientQuoteGas()'])
        base = {'from': req['payer'], 'to': self.router, 'data': self.swap_data(req, route), 'value': '0x0',
                'gasPrice': hex(max(10**9, int(self.rpc('eth_gasPrice'), 16)))}
        probes = []
        before = self.snapshot(req)
        def probe(gas):
            try:
                result = self.rpc('eth_call', [dict(base, gas=hex(gas)), 'latest'])
            except RuntimeError as error:
                require(str(error).startswith('RPC eth_call: '), 'unexpected gas probe transport failure')
                payload = json.loads(str(error)[len('RPC eth_call: '):])
                require(payload.get('data') == selector, 'gas probe failed for a reason other than gas admission')
                probes.append({'gas': gas, 'status': 'insufficient', 'revertData': selector})
                return False
            require(len(words(result)) == 12 and words(result)[11] > 0, 'gas probe did not settle')
            probes.append({'gas': gas, 'status': 'success', 'result': result})
            return True
        low, high = 1_000_000, 29_000_000
        require(not probe(low) and probe(high), 'gas boundary was not bracketed')
        while high - low > 1:
            mid = (low + high) // 2
            if probe(mid): high = mid
            else: low = mid
        require(self.snapshot(req) == before, 'gas probes changed business state')
        return {'lower': low, 'upper': high, 'probes': probes, 'call': base}

    def scenario(self, case):
        mutation = case['mutation']
        if mutation == 'safe':
            safe.execute(self, case)
            return
        if mutation == 'delay':
            delay.execute(self, case)
            return
        if mutation == 'upgrade':
            upgrades.execute(self, case)
            return
        if mutation == 'authorization':
            authorization.execute(self, case)
            return
        if mutation == 'route_corruption':
            recipe, req, route = self.prepare(case)
            bad, error, args = malformed.corrupt(route, case['corruption'])
            self.swap(recipe, req, bad, error, args, expectations={'corruption': case['corruption']})
            # Reuse the exact prepared request and approval after the reverted transaction.
            self.swap(recipe, req, route)
            return
        if mutation in ('child_oog_baseline', 'child_oog_optional'):
            recipe, req, route = self.prepare(case)
            self.send(self.accounts[0], self.gas_control, self.abi('setArmed(bool)', 'true'), label='arm-child-oog')
            spec = case['childOog']
            # An optional candidate is skipped at its registered cap; the uncapped baseline
            # consumes the whole forward and reverts the transaction as out of quote gas.
            self.swap(recipe, req, route, None if spec['optional'] else ERRORS[mutation],
                      None if spec['optional'] else [], expectations={'childOog': spec})
            self.send(self.accounts[0], self.gas_control, self.abi('setArmed(bool)', 'false'), label='disarm-child-oog')
            recipe, req, route = self.prepare(case)
            self.swap(recipe, req, route, expectations={'childOogRecovery': spec})
            return
        if mutation == 'baseline_uncapped':
            recipe, req, route = self.prepare(case)
            name = candidates(recipe['instructions'][0])[0]
            registered = words(self.view(self.registry, 'getAdapter(uint16)', self.adapters[name]['id']))[3]
            spec = dict(case['uncappedBaseline'], adapter=name, quoteGasLimit=registered)
            require(spec['transactionGas'] < registered, 'uncapped baseline must run below its registered quote budget')
            req['transactionGas'] = spec['transactionGas']
            self.swap(recipe, req, route, expectations={'uncappedBaseline': spec})
            return
        if mutation == 'gas_adjacent':
            recipe, req, route = self.prepare(case)
            witness = self.gas_boundary(req, route)
            req['transactionGas'] = witness['lower']
            self.swap(recipe, req, route, 'InsufficientQuoteGas()', [], expectations={
                'gasAdjacent': witness, 'quoteGas': dict(case['quoteGas'], gasLimit=witness['lower'])})
            req['transactionGas'] = witness['upper']
            self.swap(recipe, req, route, expectations={'gasAdjacent': witness})
            return
        expectations = {}
        if mutation in ('fee', 'recipient') or 'feeBps' in case:
            rate = case.get('feeBps', 25)
            self.fee_change(rate)
            expectations['feeBps'] = rate
        if case.get('feeCondition') is not None:
            expectations['feeCondition'] = case['feeCondition']
        recipe, req, route = self.prepare(case)
        (self.out / (case['id'] + '-prepared.json')).write_text(json.dumps({'scenario': case, 'request': req, 'route': route}, indent=2) + '\n')
        expected_args = None
        sequential = self.sequential_oracle(recipe, req) if case.get('sequentialJit') else None
        failed_calls = None
        moved = 0
        if case.get('resourceBoundary') is not None:
            boundary = case['resourceBoundary']
            expectations['resourceBoundary'] = copy.deepcopy(boundary)
            if mutation == 'resource_malformed':
                route, offset = resources.malformed(route, boundary['dimension'], boundary['value'])
                expected_args = [offset]
            elif mutation == 'resource_limit':
                if 'rejectedRecipe' in case:
                    route = encode(self.config['recipes'][case['rejectedRecipe']], self.tokens, self.adapters)
                else:
                    require(boundary['dimension'] == 'routeBytes', 'missing rejected resource recipe')
                    route += '00'
                expected_args = []
        if mutation == 'quote_gas':
            expectations['quoteGas'] = copy.deepcopy(case['quoteGas'])
            req['transactionGas'] = case['quoteGas']['gasLimit']
            expected_args = []
        if mutation == 'winner_failure':
            last = sequential[-1]
            require(candidates(recipe['instructions'][-1])[last['winner']] == 'failingClassic'
                    and last['winner'] > 0, 'failing optional candidate must win independently')
            failed_calls = []
            for row, ins in zip(sequential, recipe['instructions']):
                a = self.adapters[candidates(ins)[row['winner']]]
                failed_calls.append({'executor': a['executor'], 'pool': a['pool'], 'input': self.abi(
                    'swap(address,address,uint256,bytes)', row['tokenIn'], row['tokenOut'], row['amountIn'], '0x'+a['data'])})
            self.send(self.accounts[0], self.failure_control, self.abi('setArmed(bool)', 'true'), label='arm-post-swap-failure')
            expected_args = [last['instruction'], last['winner'], last['adapterId']]
        elif mutation == 'minimum':
            req['minAmountOut'] = 2**256 - 1
        elif mutation == 'minimum_exact':
            req['minAmountOut'] = req['simulatedNet']
            expectations['netEqualsMinimum'] = True
        elif mutation == 'minimum_one_above':
            req['minAmountOut'] = req['simulatedNet'] + 1
            expected_args = [req['simulatedNet'], req['minAmountOut']]
        elif mutation in ('deadline_equal', 'deadline_one_late'):
            timestamp = req['deadline'] + int(mutation == 'deadline_one_late')
            self.rpc('evm_setNextBlockTimestamp', [timestamp])
            expectations['blockTimestamp'] = timestamp
            if mutation == 'deadline_one_late':
                expected_args = []
        elif mutation == 'expired':
            self.rpc('evm_setNextBlockTimestamp', [req['deadline'] + 1]); self.rpc('evm_mine')
        elif mutation == 'paused':
            self.send(self.guardian, self.router, self.abi('setPaused(bool)', 'true'), label='pause')
        elif mutation == 'disabled':
            self.send(self.registry_guardian, self.registry, self.abi('disableAdapter(uint16)', self.adapters['agni']['id']), label='disable-adapter')
        elif mutation == 'stale_fee':
            self.fee_change()
        elif mutation == 'allowance':
            self.approve_exact(req['payer'], req['tokenIn'], req['amountIn'] - 1)
            require(self.number(req['tokenIn'], 'balanceOf(address)', req['payer']) >= req['amountIn'],
                    'allowance test must have sufficient funds')
            expected_args = ['ERC20: transfer amount exceeds allowance']
        elif mutation == 'balance':
            balance = self.number(req['tokenIn'], 'balanceOf(address)', req['payer'])
            moved = balance - (req['amountIn'] - 1)
            require(moved > 0, 'balance test must begin funded')
            self.send(req['payer'], req['tokenIn'], self.abi('transfer(address,uint256)', self.other, moved), label='spend-before-execution')
            require(self.number(req['tokenIn'], 'balanceOf(address)', req['payer']) == req['amountIn'] - 1
                    and self.number(req['tokenIn'], 'allowance(address,address)', req['payer'], self.router) == req['amountIn'],
                    'balance test must retain full allowance')
            expected_args = ['ERC20: transfer amount exceeds balance']
        elif mutation == 'native_value':
            req['transactionValue'] = transaction_value(req) + 1
            expected_args = []
        elif mutation == 'fee_disabled':
            self.send(self.guardian, self.router, self.abi('setFeePolicyEnabled(bytes32,bool)', req['feePolicyHash'], 'false'), label='disable-fee-policy')
            expected_args = [req['feePolicyHash']]
        elif mutation == 'recipient':
            require(req['tokenOut'] == NATIVE, 'rejecting recipient requires native output')
            req['recipient'] = self.create('RoleWallet.sol', 'E2ERejectNative', 'constructor()')
            expected_args = []
        elif mutation == 'malformed':
            expected_args = [len(bytes.fromhex(route[2:]))]
            route += '00'
        elif mutation == 'quote_baseline':
            require(req['tokenIn'] == NATIVE and recipe['instructions'][0].get('jit'),
                    'tiny quote scenario requires a native-funded JIT baseline')
            req['amountIn'], req['minAmountOut'] = 1, 0
            expected_args = [0, self.adapters[candidates(recipe['instructions'][0])[0]]['id']]
        elif mutation == 'stale_engine':
            self.send(self.guardian, self.router, self.abi('setPaused(bool)', 'true'), label='pause')
            limits = '(' + ','.join(self.base_envs[k] for k in ['ROUTER_MAX_INSTRUCTIONS', 'ROUTER_MAX_JIT_CANDIDATES', 'ROUTER_MAX_MERGE_INPUTS', 'ROUTER_MAX_ROUTE_BYTES', 'ROUTER_MAX_QUOTE_GAS', 'ROUTER_QUOTE_GAS_RESERVE']) + ')'
            self.engine = self.create('RouterEngine.sol', 'RouterEngine', 'constructor(address,address,(uint16,uint8,uint8,uint32,uint32,uint32))', self.router, self.registry, limits)
            self.governance(self.router, self.abi('setEngine(address)', self.engine), 'engine-change')
            self.wallet(self.operator, self.op_owners, self.router, self.abi('setPaused(bool)', 'false'), 'resume')
        elif mutation == 'price':
            a = self.adapters['moeClassic']; reserves = words(self.view(a['pool'], 'getReserves()'))
            token0 = address(words(self.view(a['pool'], 'token0()'))[0])
            amount = reserves[0 if token0 == self.tokens['WMNT'] else 1] // 5
            self.rpc('anvil_setBalance', [self.other, hex(amount + 100 * 10**18)])
            competing = dict(case, amountIn=str(amount), mutation=None)
            r, request, data = self.prepare(competing, user=self.other, recipient=self.other)
            self.swap(r, request, data)
        self.swap(recipe, req, route, ERRORS.get(mutation), expected_args, case.get('expectedQuoteFailures'),
                  case.get('expectedJitCondition'), expectations, sequential, failed_calls)
        if mutation in ERRORS:
            # A rejected prepared transaction must leave subsequent fresh execution usable.
            if mutation == 'paused':
                self.wallet(self.operator, self.op_owners, self.router, self.abi('setPaused(bool)', 'false'), 'resume')
            if mutation == 'disabled':
                self.governance(self.registry, self.abi('enableAdapter(uint16)', self.adapters['agni']['id']), 'restore-adapter')
            if mutation == 'balance':
                self.send(self.other, req['tokenIn'], self.abi('transfer(address,uint256)', req['payer'], moved), label='restore-test-funds')
            if mutation == 'fee_disabled':
                self.governance(self.router, self.abi('setFeePolicyEnabled(bytes32,bool)', req['feePolicyHash'], 'true'), 'restore-fee-policy')
            if mutation == 'winner_failure':
                self.send(self.accounts[0], self.failure_control, self.abi('setArmed(bool)', 'false'), label='disarm-post-swap-failure')
            fresh_recipe, fresh_req, fresh_route = self.prepare(case)
            fresh_oracle = self.sequential_oracle(fresh_recipe, fresh_req) if case.get('sequentialJit') else None
            self.swap(fresh_recipe, fresh_req, fresh_route, sequential=fresh_oracle)
        elif mutation == 'sequence':
            r, request, data = self.prepare(case, user=self.other)
            self.swap(r, request, data)
            r, request, data = self.prepare(case)
            self.swap(r, request, data)

    def run(self):
        try:
            self.stage('Preflight and isolated production build', self.prepare_environment)
            self.stage('Start and verify owned Anvil fork', self.start_node)
            self.stage('Official deployment and governed bootstrap', self.deploy)
            self.stage('Acquire real tokens and seed historical balances', self.fund)
            baseline_profile = copy.deepcopy(self.profile)
            for case in self.cases:
                snapshot = self.rpc('evm_snapshot')
                self.group = case['id']
                self.engine = self.baseline_engine
                self.profile = copy.deepcopy(baseline_profile)
                for f in (self.work / 'deployments').glob('fee-policy-*.json'):
                    f.unlink()
                result = {'id': case['id'], 'status': 'running', 'firstTransaction': len(self.report['transactions'])}
                self.report['scenarios'].append(result); self.save()
                print('Scenario: ' + case['id'], flush=True)
                try:
                    self.scenario(case)
                    result['status'] = 'passed'
                except RunInterrupted as error:
                    result.update(status='interrupted', error=self.redact(error))
                    raise
                except Exception as error:
                    result.update(status='failed', error=self.redact(error))
                finally:
                    result['transactionCount'] = len(self.report['transactions']) - result['firstTransaction']
                    require(self.rpc('evm_revert', [snapshot]), 'scenario snapshot restore failed')
                    self.save()
            require(len(self.report['scenarios']) == len(self.cases) and all(c['status'] == 'passed' for c in self.report['scenarios']), 'one or more scenarios failed')
            for f, digest in self.source_hashes.items():
                require(hashlib.sha256((ROOT / f).read_bytes()).hexdigest() == digest, 'source changed during E2E: ' + f)
            self.command('final-gas-profile', ['python3', 'tools/gas-report.py', 'check'], ROOT)
            self.report['status'] = 'success'
        except Exception as error:
            status = 'interrupted' if isinstance(error, RunInterrupted) else 'failed'
            self.report.update(status=status, error=self.redact(error))
            for stage in self.report['stages']:
                if stage['status'] == 'running':
                    stage['status'] = status
        finally:
            if self.node is not None:
                self.node.terminate()
                try:
                    self.node.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    self.node.kill(); self.node.wait()
                self.node_log.close()
                (self.out / 'anvil.log').write_text(self.redact((self.work / 'anvil.log').read_text(errors='replace')))
            if self.temp:
                self.temp.cleanup()
            self.report['finishedAt'] = datetime.now(timezone.utc).isoformat()
            self.report['executedScenarioCount'] = len(self.report['scenarios'])
            self.report['passedScenarioCount'] = sum(s['status'] == 'passed' for s in self.report['scenarios'])
            self.save()
            rows = '\n'.join('| ' + c['id'] + ' | ' + c['status'] + ' |' for c in self.report['scenarios'])
            (self.out / 'report.md').write_text('# Deployment-to-settlement E2E\n\nStatus: **' + self.report['status'] + '**\n\n' +
                self.report['scope'] + '\n\n| Scenario | Result |\n|---|---|\n' + rows +
                '\n\nSee report.json for requests, mined receipts, revert traces and source fingerprints.\n' +
                'Scenario snapshots are reverted after each case; saved receipts describe that case, not the final node state.\n')
            print('Report: ' + str(self.out / 'report.json'), flush=True)
        return 0 if self.report['status'] == 'success' else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--scenario', help='Run exactly one named scenario after a fresh deployment')
    parser.add_argument('--governance-profile', choices=['mantle-mainnet', 'mantle-sepolia'], default='mantle-mainnet',
                        help='Select only the YAML governance delay; fork chain/pools remain Mantle mainnet')
    parser.add_argument('--list', action='store_true', help='List scenarios without RPC or deployment')
    args = parser.parse_args()
    if args.list:
        config = json.loads((ROOT / 'test/e2e/scenarios.json').read_text())
        for case in validate_scenarios(config, None):
            print(case['id'])
        return 0
    # Interruptions also use the runner's finally cleanup and failed report path.
    def interrupted(signum, frame):
        raise RunInterrupted('interrupted by signal ' + str(signum))
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    return Runner(args.scenario, args.governance_profile).run()


if __name__ == '__main__':
    sys.exit(main())
