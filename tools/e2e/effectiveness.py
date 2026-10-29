#!/usr/bin/env python3
"""Replay saved E2E evidence through the real Runner assertions and inject data faults.

No RPC or transactions are performed. This tests oracle sensitivity, not mutated
production bytecode, line coverage, or the trustworthiness of an archive provider.
"""
import argparse
import copy
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import subprocess
from types import SimpleNamespace

from runner import Runner, ROOT, NATIVE, SETTLED, clean_env, require
from routes import encode, words, address
from jit import flatten
import resources
import authorization
import upgrades
import delay
import safe

HOP = 'HopExecuted(uint16,uint8,uint16,uint256,uint256)'
POLICY = 'FeePolicyRegistered(bytes32,uint8,uint16,address)'
OTHER = '0x' + '12' * 20
HASH = '0x' + 'ab' * 32


@lru_cache(maxsize=8192)
def cast(*args):
    require(args[0] in ('calldata', 'keccak', 'sig', 'abi-decode'), 'only offline Cast operations are allowed')
    result = subprocess.run(['cast', *args], capture_output=True, text=True, env=clean_env(), timeout=30)
    if result.returncode:
        raise ValueError('offline ABI operation failed: ' + result.stderr)
    return result.stdout.strip()


def packed(values):
    return '0x' + ''.join(int(v).to_bytes(32, 'big').hex() for v in values)


def normalize_revert_args(types, values):
    """Cast JSON preserves large uints as decimal strings; live expectations use ints."""
    kinds = types.split(',') if types else []
    require(len(kinds) == len(values), 'decoded revert argument count mismatch')
    return [int(value) if kind == 'uint' or (kind.startswith('uint') and kind[4:].isdigit()) else value
            for kind, value in zip(kinds, values)]


def state(value):
    return ({(r['token'], r['holder']): int(r['balance']) for r in value['tokenBalances']},
            {a: int(v) for a, v in value['nativeBalances'].items()},
            {(r['token'], r['owner'], r['spender']): int(r['amount']) for r in value['allowances']},
            value['poolState'].copy())


def engine_at(report, scenario, receipt):
    """Bind replay to the Engine created before this swap within its snapshot branch."""
    engine=report['deployment']['engine']
    cutoff=(int(receipt['blockNumber'],16),int(receipt['transactionIndex'],16))
    for t in report['transactions']:
        if t['scenario']!=scenario or t.get('label')!='deploy-RouterEngine':continue
        rc=t['receipt']
        if (int(rc['blockNumber'],16),int(rc['transactionIndex'],16)) < cutoff:
            engine=rc['contractAddress'].lower()
    return engine


class Archive:
    def __init__(self, path):
        self.path = Path(path)
        self.report = json.loads(self.path.read_text())
        require(self.report['status'] == 'success' and self.report['completeSuite'], 'requires a successful full E2E report')
        self.config = json.loads((ROOT / 'test/e2e/scenarios.json').read_text())
        self.network = json.loads((ROOT / 'test/e2e/mantle.json').read_text())
        self.case = {c['id']: c for c in self.config['scenarios']}
        observed = [c['id'] for c in self.report['scenarios']]
        require(len(observed) == len(set(observed)) and set(observed) == set(self.case)
                and all(c['status'] == 'passed' for c in self.report['scenarios']), 'scenario inventory mismatch')
        self.oracle_hashes = {}
        for name in ('tools/e2e/runner.py', 'tools/e2e/routes.py', 'tools/e2e/jit.py', 'tools/e2e/resources.py', 'tools/e2e/quote_gas.py', 'tools/e2e/malformed.py', 'tools/e2e/authorization.py', 'tools/e2e/upgrades.py', 'tools/e2e/delay.py', 'tools/e2e/safe.py',
                     'test/e2e/vendor/safe-1.5.0/manifest.json', 'test/e2e/vendor/safe-1.5.0/safe-smart-account-1.5.0.tgz',
                     'deploy-config/mantle-mainnet/default.yaml', 'deploy-config/mantle-sepolia/default.yaml',
                     'test/e2e/scenarios.json', 'test/e2e/mantle.json', 'test/e2e/FailureExecutor.sol', 'test/e2e/GasQuoter.sol', 'test/e2e/UpgradeTargets.sol'):
            digest = hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
            require(self.report['source']['fileHashes'][name] == digest, 'report does not match current oracle/config: ' + name)
            self.oracle_hashes[name] = digest
        self.policies = {}
        topic = cast('keccak', POLICY)
        for tx in self.report['transactions']:
            for log in tx['receipt']['logs']:
                if log['topics'] and log['topics'][0] == topic:
                    terms = [int(log['topics'][2], 16), *words(log['data']), 1]
                    key = log['topics'][1]
                    require(key not in self.policies or self.policies[key] == terms, 'conflicting policy evidence')
                    self.policies[key] = terms
        self.by_route = {encode(r, self.network['tokens'], self.report['deployment']['adapters']): r
                         for r in self.config['recipes'].values()}

    def context(self, swap, branch=None):
        matches = [t for t in (branch or self.report)['transactions'] if t.get('label') == 'swap'
                   and t['scenario'] == swap['scenario'] and t['receipt']['transactionHash'] == swap['transactionHash']]
        require(len(matches) == 1, 'swap receipt is missing or ambiguous within its snapshot branch')
        tx = copy.deepcopy(matches[0])
        index = int(tx['receipt']['transactionIndex'], 16)
        canonical = {'hash': tx['canonicalBlockHash'], 'number': tx['receipt']['blockNumber'],
                     'timestamp': hex(swap['minedTimestamp']),
                     'transactions': ['0x' + '00' * 32] * index + [swap['transactionHash']]}
        case = self.case.get(swap['scenario'])
        recipe = swap['referenceRecipe'] if branch else self.config['recipes'][case['recipe']] if case else self.by_route[swap['route']]
        engine = engine_at(self.report, swap['scenario'], tx['receipt'])
        expected_args = None
        if swap.get('expectedRevertData') is not None:
            types = swap['expectedError'].split('(', 1)[1][:-1]
            expected_args = json.loads(cast('abi-decode', '--json', 'f()(' + types + ')',
                                           '0x' + swap['expectedRevertData'][10:])) if types else []
            if isinstance(expected_args, dict):
                require(expected_args.get('success') is True, 'cannot decode expected revert arguments')
                expected_args = expected_args['data']
            expected_args = normalize_revert_args(types, expected_args)
        return {'swap': copy.deepcopy(swap), 'tx': tx, 'canonical': canonical, 'recipe': recipe,
                'engine': engine, 'nonce': int(tx['transaction']['nonce'], 16),
                'afterNonce': int(tx['transaction']['nonce'], 16) + 1, 'active': 0,
                'args': expected_args, 'quoteFailures': case.get('expectedQuoteFailures') if case else None,
                'policy': list(self.policies[swap['request']['feePolicyHash']]),
                'jitCondition': case.get('expectedJitCondition') if case and not branch else None}

    def replay(self, context):
        c = copy.deepcopy(context)
        s, tx = c['swap'], c['tx']
        case = self.case.get(s['scenario'])
        if case and case.get('sequentialJit') and 'referenceRecipe' not in s:
            require(s.get('sequentialOracle') is not None, 'required sequential oracle missing')
            if s.get('expectedError'):
                require(s.get('failedExecutorCalls') is not None, 'required failed dispatch witness missing')
        if case and case.get('resourceBoundary') and (case['mutation'] is None or s.get('expectedError')):
            require(s.get('expectations', {}).get('resourceBoundary') == case['resourceBoundary'],
                    'required resource boundary missing or changed')
        if case and case['mutation'] == 'quote_gas' and s.get('expectedError'):
            require(s.get('expectations', {}).get('quoteGas') == case['quoteGas'], 'required gas witness missing or changed')
        if case and case.get('childOog'):
            case_swaps = [x for x in self.report['swaps'] if x['scenario'] == s['scenario']]
            require(len(case_swaps) == 2, 'child OOG recovery missing')
            key = 'childOog' if s['transactionHash'] == case_swaps[0]['transactionHash'] else 'childOogRecovery'
            require(s.get('expectations', {}).get(key) == case['childOog'], 'required child OOG witness missing')
        if case and case['mutation'] == 'baseline_uncapped':
            witness = s.get('expectations', {}).get('uncappedBaseline') or {}
            require(witness.get('transactionGas') == case['uncappedBaseline']['transactionGas'],
                    'required uncapped baseline witness missing or changed')
        if case and case['mutation'] == 'gas_adjacent':
            require(s.get('expectations', {}).get('gasAdjacent') is not None, 'required gas threshold witness missing')
            if s['expectedError']:
                require(s['expectations'].get('quoteGas') == dict(case['quoteGas'], gasLimit=s['request']['transactionGas']),
                        'required gas threshold prefix missing')
        if case and case['mutation'] == 'route_corruption' and s['expectedError']:
            require(s.get('expectations', {}).get('corruption') == case['corruption'], 'required corruption witness missing')
        r = Runner.__new__(Runner)
        r.router = self.report['deployment']['router']
        r.engine = c['engine']
        r.network = self.network
        r.tokens = {k: v.lower() for k, v in self.network['tokens'].items()}
        r.adapters = self.report['deployment']['adapters']
        r.treasury = address(self.policies[s['request']['feePolicyHash']][2])
        r.group, r.report = s['scenario'], {'transactions': [], 'swaps': []}
        r.node, r.port, r.rpc_url = SimpleNamespace(poll=lambda: None), 1, 'http://127.0.0.1:1'
        r.save = lambda: None
        r.command = lambda label, args, **kwargs: cast(*map(str, args[1:]))
        snapshots = iter([state(s['before']), state(s['after'])])
        r.snapshot = lambda req: next(snapshots)
        nonce_reads = []
        def rpc(method, params=None):
            if method == 'eth_gasPrice': return tx['request']['gasPrice']
            if method == 'eth_getTransactionCount':
                nonce_reads.append(True)
                return hex(c['nonce'] if len(nonce_reads) == 1 else c['afterNonce'])
            if method == 'eth_sendTransaction': return s['transactionHash']
            if method == 'eth_getTransactionReceipt': return tx['receipt']
            if method == 'eth_getBlockByNumber': return c['canonical']
            if method == 'eth_getTransactionByHash': return tx['transaction']
            if method == 'debug_traceTransaction': return tx.get('trace', {'output': '0x'})
            raise ValueError('unexpected RPC operation in offline replay: ' + method)
        def view(target, signature, *args):
            if signature in resources.GETTERS.values():
                key = {'MAX_INSTRUCTIONS()': 'ROUTER_MAX_INSTRUCTIONS', 'MAX_JIT_CANDIDATES()': 'ROUTER_MAX_JIT_CANDIDATES',
                       'MAX_MERGE_INPUTS()': 'ROUTER_MAX_MERGE_INPUTS', 'MAX_ROUTE_BYTES()': 'ROUTER_MAX_ROUTE_BYTES'}[signature]
                return packed([int(self.report['releaseParameters'][key])])
            if signature == 'getFeePolicy(bytes32)': return packed(c['policy'])
            if signature == 'executionActive()': return packed([c['active']])
            if signature == 'quoteExactIn(address,address,uint256,bytes)':
                q = next(q for q in s['quoteComparison'] if r.adapters[q['adapter']]['quoter'] == target)
                if q['amountOut'] is None: raise RuntimeError('execution reverted: recorded quote failure')
                return packed([int(q['amountOut'])])
            raise ValueError('unexpected view in offline replay: ' + signature)
        r.rpc, r.view = rpc, view
        r.swap(c['recipe'], s['request'], s['route'], s['expectedError'], c['args'], c['quoteFailures'],
               c['jitCondition'], s.get('expectations'), s.get('sequentialOracle'), s.get('failedExecutorCalls'))

    def select(self, name, failed=False):
        return self.context(next(s for s in self.report['swaps'] if s['scenario'] == name
                                 and bool(s['expectedError']) == failed))


def event(c, signature):
    topic = cast('keccak', signature)
    return next(l for l in c['tx']['receipt']['logs'] if l['topics'] and l['topics'][0] == topic)


def event_word(c, signature, index, change):
    log = event(c, signature); data = words(log['data']); data[index] = change(data[index]); log['data'] = packed(data)


def balance(c, holder, token=None, delta=1):
    req = c['swap']['request']
    token = token or (req['tokenOut'] if req['tokenOut'] != NATIVE else c['wmnt'])
    row = next(r for r in c['swap']['after']['tokenBalances'] if r['holder'] == holder and r['token'] == token)
    row['balance'] = str(int(row['balance']) + delta)


def allowance(c, owner, spender=None, delta=1):
    row = next(r for r in c['swap']['after']['allowances'] if r['owner'] == owner and (spender is None or r['spender'] == spender))
    row['amount'] = str(int(row['amount']) + delta)


def mutations(archive):
    cases = []
    def add(name, scenario, change, reason, failed=False):
        c = archive.select(scenario, failed)
        c['wmnt'] = archive.network['tokens']['WMNT'].lower()
        cases.append((name, c, change, reason))
    # Metadata and transaction behavior: Runner.send itself is exercised, not replaced.
    for name, key, value in [('wrong-destination', 'to', OTHER), ('wrong-native-value', 'value', '0x1'),
                             ('wrong-chain-id', 'chainId', '0x1'), ('wrong-transaction-hash', 'hash', HASH),
                             ('wrong-sender', 'from', OTHER), ('wrong-calldata', 'input', '0x1234')]:
        add(name, 'native-input', lambda c, k=key, v=value: c['tx']['transaction'].__setitem__(k, v), 'transaction')
    add('wrong-receipt-hash', 'native-input', lambda c: c['tx']['receipt'].__setitem__('transactionHash', HASH), 'receipt')
    add('noncanonical-block', 'native-input', lambda c: c['tx']['receipt'].__setitem__('blockHash', HASH), 'receipt')
    add('out-of-range-transaction-index', 'native-input', lambda c: c['tx']['receipt'].__setitem__('transactionIndex', '0x1'), 'receipt')
    add('nonce-not-consumed', 'native-input', lambda c: c.__setitem__('afterNonce', c['nonce']), 'nonce')
    add('success-recorded-as-revert', 'native-input', lambda c: c['tx']['receipt'].__setitem__('status', '0x0'), 'status')
    # Accounting independently observed after the transaction.
    add('recipient-underpaid', 'erc20-input', lambda c: balance(c, c['swap']['request']['recipient'], delta=-1), 'actual funds')
    add('treasury-underpaid', 'fee-native-output', lambda c: balance(c, address(archive.policies[c['swap']['request']['feePolicyHash']][2]), delta=-1), 'actual funds')
    add('router-dust-spent', 'erc20-input', lambda c: balance(c, archive.report['deployment']['router'], delta=-1), 'actual funds')
    add('engine-dust-spent', 'erc20-input', lambda c: balance(c, c['engine'], delta=-1), 'actual funds')
    add('old-engine-dust-spent', 'engine-changed', lambda c: balance(c, archive.report['deployment']['engine'], delta=-1), 'actual funds')
    def other_user(c):
        req = c['swap']['request']; actors = {req['payer'], req['recipient'], archive.report['deployment']['router'], c['engine'], address(archive.policies[req['feePolicyHash']][2])}
        who = next(h for h in c['swap']['after']['nativeBalances'] if h not in actors)
        balance(c, who)
    add('other-user-balance-changed', 'erc20-input', other_user, 'actual funds')
    add('payer-allowance-leftover', 'erc20-input', lambda c: allowance(c, c['swap']['request']['payer'], archive.report['deployment']['router']), 'actual funds')
    add('venue-allowance-leftover', 'erc20-input', lambda c: allowance(c, c['engine']), 'actual funds')
    def native_change(c, who, delta):
        native = c['swap']['after']['nativeBalances']; native[who] = str(int(native[who]) + delta)
    add('native-recipient-underpaid', 'native-output', lambda c: native_change(c, c['swap']['request']['recipient'], -1), 'actual funds')
    add('native-input-not-paid', 'native-input', lambda c: native_change(c, c['swap']['request']['payer'], c['swap']['request']['amountIn']), 'actual funds')
    add('gas-cost-ignored', 'native-input', lambda c: native_change(c, c['swap']['request']['payer'], int(c['tx']['receipt']['gasUsed'],16)*int(c['tx']['receipt']['effectiveGasPrice'],16)), 'actual funds')
    def pool_change(c):
        pool = archive.report['deployment']['adapters']['moeClassic']['pool']
        raw = c['swap']['after']['poolState'][pool]
        c['swap']['after']['poolState'][pool] = raw[:-1] + ('1' if raw[-1] != '1' else '2')
    add('unused-pool-state-changed', 'erc20-input', pool_change, 'unused pool')
    # Events and route semantics.
    add('missing-settlement', 'erc20-input', lambda c: c['tx']['receipt']['logs'].remove(event(c, SETTLED)), 'settlement')
    add('duplicate-settlement', 'erc20-input', lambda c: c['tx']['receipt']['logs'].append(copy.deepcopy(event(c, SETTLED))), 'settlement')
    add('wrong-indexed-recipient', 'erc20-input', lambda c: event(c, SETTLED)['topics'].__setitem__(3, '0x' + '00'*12 + OTHER[2:]), 'indexed settlement')
    for name, index, message in [('wrong-execution-version',0,'request identity'),('wrong-gross',9,'gross mismatch'),('wrong-fee',10,'fee/net'),('wrong-net',11,'fee/net')]:
        add(name, 'erc20-input', lambda c, i=index: event_word(c, SETTLED, i, lambda v: v+1), message)
    add('wrong-hop-input', 'split-merge', lambda c: event_word(c, HOP, 3, lambda v: v+1), 'ledger invariant')
    add('wrong-hop-output', 'split-merge', lambda c: event_word(c, HOP, 4, lambda v: v+1), 'ledger invariant')
    def wrong_winner(c):
        log = event(c, HOP); values = words(log['data']); choices = c['recipe']['instructions'][0]['candidates']
        values[1] = (values[1]+1) % len(choices)
        values[2] = archive.report['deployment']['adapters'][choices[values[1]]]['id']
        log['data'] = packed(values)
    add('nonoptimal-jit-winner', 'jit-competition', wrong_winner, 'JIT winner')
    def healthy_optional(c):
        next(q for q in c['swap']['quoteComparison'] if q['adapter'] == 'oku')['amountOut'] = '1'
    add('optional-failure-not-exercised', 'jit-optional-unavailable', healthy_optional, 'optional quote failures')
    def unmet_minimum(c):
        c['swap']['request']['minAmountOut'] = words(event(c, SETTLED)['data'])[11] + 1
        req = c['swap']['request']
        fields = [req[k] for k in ('tokenIn','tokenOut','amountIn','minAmountOut','recipient','deadline','feePolicyHash','executionVersion')]
        from runner import SWAP
        c['tx']['transaction']['input'] = cast('calldata', SWAP, '('+','.join(map(str,fields))+')', c['swap']['route'])
    add('net-below-user-minimum', 'erc20-input', unmet_minimum, 'fee/net')
    add('sticky-execution-context', 'erc20-input', lambda c: c.__setitem__('active', 1), 'execution guard')
    # Failed transactions must fail for the intended reason and roll back business state.
    add('failure-recorded-as-success', 'insufficient-allowance', lambda c: c['tx']['receipt'].__setitem__('status','0x1'), 'status', True)
    add('wrong-revert-selector', 'insufficient-allowance', lambda c: c['tx']['trace'].__setitem__('output','0x12345678'), 'revert selector', True)
    add('wrong-revert-arguments', 'insufficient-allowance', lambda c: c['tx']['trace'].__setitem__('output',cast('calldata','Error(string)','ERC20: transfer amount exceeds balance')), 'revert arguments', True)
    add('failed-swap-token-leak', 'minimum-output', lambda c: balance(c,c['swap']['request']['recipient']), 'roll back', True)
    add('failed-swap-allowance-consumed', 'minimum-output', lambda c: allowance(c,c['swap']['request']['payer'],archive.report['deployment']['router'],-1), 'roll back', True)
    add('failed-swap-pool-changed', 'minimum-output', pool_change, 'roll back', True)
    add('failed-swap-emitted-log', 'minimum-output', lambda c: c['tx']['receipt']['logs'].append({'address':OTHER,'topics':[],'data':'0x'}), 'emitted logs', True)
    add('tie-selects-later-candidate', 'jit-equal-quotes', wrong_winner, 'JIT winner')
    add('threshold-blocked-switches-candidate', 'jit-threshold-blocked', wrong_winner, 'JIT winner')
    def remove_better_quote(c):
        quotes = c['swap']['quoteComparison']
        quotes[1]['amountOut'] = quotes[0]['amountOut']
    add('threshold-blocked-without-better-quote', 'jit-threshold-blocked', remove_better_quote, 'JIT condition was not exercised')
    add('threshold-met-without-qualifying-quote', 'jit-threshold-met', remove_better_quote, 'JIT condition was not exercised')
    def later_hop(c, index, field):
        logs = [l for l in c['tx']['receipt']['logs'] if l['topics'] and l['topics'][0] == cast('keccak', HOP)]
        data = words(logs[index]['data']); data[field] += 1; logs[index]['data'] = packed(data)
    add('merge-split-wrong-remainder', 'merge-then-split', lambda c: later_hop(c, 3, 3), 'ledger invariant')
    add('shared-pool-wrong-second-output', 'shared-pool-split', lambda c: later_hop(c, 1, 4), 'ledger invariant')
    add('deadline-equality-mined-too-early', 'deadline-equality',
        lambda c: c['canonical'].__setitem__('timestamp', hex(c['swap']['request']['deadline'] - 1)), 'deadline boundary')
    add('deadline-expiry-mined-on-deadline', 'deadline-one-second-late',
        lambda c: c['canonical'].__setitem__('timestamp', hex(c['swap']['request']['deadline'])), 'deadline boundary', True)
    def loosen_exact_minimum(c):
        c['swap']['request']['minAmountOut'] -= 1
        req = c['swap']['request']
        fields = [req[k] for k in ('tokenIn','tokenOut','amountIn','minAmountOut','recipient','deadline','feePolicyHash','executionVersion')]
        from runner import SWAP
        c['tx']['transaction']['input'] = cast('calldata', SWAP, '('+','.join(map(str,fields))+')', c['swap']['route'])
    add('exact-minimum-not-exercised', 'minimum-exact-net', loosen_exact_minimum, 'exact minimum boundary')
    add('configured-minimum-fee-not-exercised', 'fee-minimum-rate',
        lambda c: c['policy'].__setitem__(1, 25), 'configured fee boundary')
    def no_rounding_to_zero(c):
        event_word(c, HOP, 4, lambda _: 10000)
        for index, value in [(9, 10000), (10, 1), (11, 9999)]:
            event_word(c, SETTLED, index, lambda _, v=value: v)
    add('fee-rounding-zero-not-exercised', 'fee-rounds-to-zero', no_rounding_to_zero, 'fee rounding boundary')
    add('later-jit-uses-original-input', 'jit-two-hop-roundtrip',
        lambda c: c['swap']['sequentialOracle'][1].__setitem__('amountIn', str(c['swap']['request']['amountIn'])),
        'previous actual output')
    add('later-jit-wrong-selected-index', 'jit-two-hop-roundtrip', lambda c: later_hop(c, 1, 1),
        'ledger invariant')
    add('sequential-quote-winner-corrupted', 'jit-three-hop-shared-pools',
        lambda c: c['swap']['sequentialOracle'][2].__setitem__('winner', 99), 'oracle winner mismatch')
    add('sequential-actual-output-corrupted', 'jit-two-hop-roundtrip',
        lambda c: c['swap']['sequentialOracle'][-1].__setitem__('amountOut', str(int(c['swap']['sequentialOracle'][-1]['amountOut'])+1)),
        'state-aware oracle')
    def append_fallback(c):
        call = copy.deepcopy(next(n for n in flatten(c['tx']['trace']) if n.get('type') == 'DELEGATECALL'
                                  and n.get('to', '').lower() == archive.report['deployment']['adapters']['failingClassic']['executor']))
        c['tx']['trace'].setdefault('calls', []).append(call)
    add('failed-winner-falls-back', 'jit-winner-execution-failure', append_fallback, 'unexpected executor or fallback', True)
    def remove_pool_swap(c):
        executor = archive.report['deployment']['adapters']['failingClassic']['executor']
        node = next(n for n in flatten(c['tx']['trace']) if n.get('type') == 'DELEGATECALL' and n.get('to','').lower() == executor)
        node['calls'] = []
    add('failure-before-real-pool-swap', 'jit-later-winner-execution-failure', remove_pool_swap, 'complete the real pool swap', True)
    add('missing-sequential-witness', 'jit-two-hop-roundtrip',
        lambda c: c['swap'].__setitem__('sequentialOracle', None), 'required sequential oracle missing')
    def wrong_failure_quote(c):
        quoter = archive.report['deployment']['adapters']['failingClassic']['quoter']
        node = next(n for n in flatten(c['tx']['trace']) if n.get('to','').lower() == quoter
                    and n.get('input','').startswith(cast('sig','quoteExactIn(address,address,uint256,bytes)')))
        node['output'] = packed([1])
    add('failed-winner-quote-not-confirmed', 'jit-winner-execution-failure', wrong_failure_quote,
        'quote return differs', True)
    add('resource-boundary-witness-missing', 'resource-instructions-max',
        lambda c: c['swap']['expectations'].pop('resourceBoundary'), 'required resource boundary')
    add('resource-boundary-count-wrong', 'resource-candidates-max',
        lambda c: c['swap']['expectations']['resourceBoundary'].__setitem__('value', 7), 'required resource boundary')
    def missing_quote(c):
        quoter = archive.report['deployment']['adapters']['moeClassic']['quoter']
        def remove(node):
            for child in node.get('calls', [])[:]:
                if child.get('to', '').lower() == quoter:
                    node['calls'].remove(child)
                    return True
                if remove(child): return True
            return False
        require(remove(c['tx']['trace']), 'quote mutation target missing')
    add('resource-candidate-silently-skipped', 'resource-candidates-max', missing_quote, 'candidate quote trace')
    add('resource-over-limit-wrong-error', 'resource-instructions-over',
        lambda c: c['tx']['trace'].__setitem__('output', cast('calldata', 'MalformedRoute(uint256)', '3')),
        'revert selector', True)
    add('resource-merge-wrong-error-offset', 'resource-merge-one',
        lambda c: c['tx']['trace'].__setitem__('output', cast('calldata', 'MalformedRoute(uint256)', '3')),
        'revert arguments', True)
    add('resource-byte-max-not-reached', 'resource-route-bytes-max',
        lambda c: c['swap'].__setitem__('route', c['swap']['route'][:-2]), 'resource boundary was not exercised')
    add('resource-byte-limit-token-leak', 'resource-route-bytes-over',
        lambda c: balance(c, c['swap']['request']['recipient']), 'roll back', True)
    add('gas-budget-witness-missing', 'gas-optional-budget',
        lambda c: c['swap']['expectations'].pop('quoteGas'), 'required gas witness', True)
    add('gas-budget-baseline-not-quoted', 'gas-optional-budget', missing_quote, 'gas budget quote prefix', True)
    add('gas-budget-mined-with-different-limit', 'gas-optional-budget',
        lambda c: c['tx']['transaction'].__setitem__('gas', hex(29000000)), 'transaction identity', True)
    add('gas-budget-wrong-failure-kind', 'gas-optional-budget',
        lambda c: c['tx']['trace'].__setitem__('output', cast('calldata', 'QuoteFailed(uint16,uint16)', '0', '3')),
        'revert selector', True)
    add('uncapped-baseline-witness-removed', 'gas-baseline-budget',
        lambda c: c['swap']['expectations'].pop('uncappedBaseline'), 'required uncapped baseline witness')
    add('uncapped-baseline-mined-with-different-limit', 'gas-baseline-budget',
        lambda c: c['tx']['transaction'].__setitem__('gas', hex(29000000)), 'transaction identity')
    def uncapped_quote(c):
        target = archive.report['deployment']['adapters']['agni']['quoter']
        return next(n for n in flatten(c['tx']['trace']) if n.get('to', '').lower() == target)
    add('uncapped-baseline-funded-at-cap', 'gas-baseline-budget',
        lambda c: uncapped_quote(c).__setitem__('gas', hex(30_000_000)),
        'funded at its registered budget')
    def child_node(c):
        name = archive.case[c['swap']['scenario']]['childOog']['adapter']
        target = archive.report['deployment']['adapters'][name]['quoter']
        return next(n for n in flatten(c['tx']['trace']) if n.get('to', '').lower() == target)
    add('child-oog-is-ordinary-revert', 'child-oog-static-baseline',
        lambda c: child_node(c).__setitem__('error', 'execution reverted'), 'did not exhaust', True)
    add('child-oog-has-unused-gas', 'child-oog-mutable-optional',
        lambda c: child_node(c).__setitem__('gasUsed', hex(99999)), 'did not exhaust')
    add('child-oog-wrong-call-mode', 'child-oog-mutable-baseline',
        lambda c: child_node(c).__setitem__('type', 'STATICCALL'), 'quote mode', True)
    add('child-oog-wrong-amount', 'child-oog-static-optional',
        lambda c: child_node(c).__setitem__('input', child_node(c)['input'][:-2] + 'ff'), 'quote sequence')
    add('child-oog-witness-removed', 'child-oog-static-optional',
        lambda c: c['swap']['expectations'].pop('childOog'), 'required child OOG witness')
    add('child-oog-optional-wrong-winner', 'child-oog-mutable-optional', wrong_winner, 'child OOG winner')
    add('gas-threshold-not-adjacent', 'gas-adjacent-optional',
        lambda c: c['swap']['expectations']['gasAdjacent'].__setitem__('lower', 1_000_000), 'not adjacent')
    add('gas-threshold-witness-removed', 'gas-adjacent-optional',
        lambda c: c['swap']['expectations'].pop('gasAdjacent'), 'required gas threshold witness')
    add('gas-threshold-missing-probes', 'gas-adjacent-optional',
        lambda c: c['swap']['expectations']['gasAdjacent'].__setitem__('probes', []), 'probe endpoints missing')
    add('gas-threshold-wrong-request', 'gas-adjacent-optional',
        lambda c: c['swap']['expectations']['gasAdjacent']['call'].__setitem__('data', '0x'), 'request binding')
    add('corruption-witness-missing', 'route-duplicate-merge',
        lambda c: c['swap']['expectations'].pop('corruption'), 'required corruption witness', True)
    add('corruption-wrong-bytes', 'route-token-index',
        lambda c: c['swap'].__setitem__('route', c['swap']['route'][:-2] + 'ff'), 'corruption witness', True)
    add('corruption-wrong-error-offset', 'route-truncated-payload',
        lambda c: c['tx']['trace'].__setitem__('output', cast('calldata', 'MalformedRoute(uint256)', '63')),
        'revert arguments', True)
    add('corruption-token-leak', 'route-consumed-slot',
        lambda c: balance(c, c['swap']['request']['recipient']), 'roll back', True)
    return cases


def _assess(path, output):
    archive = Archive(path)
    result = {'schemaVersion': 1, 'sourceReport': str(archive.path.resolve()),
              'sourceReportSha256': hashlib.sha256(archive.path.read_bytes()).hexdigest(),
              'assessmentToolSha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
              'oracleSourceHashes': archive.oracle_hashes,
              'scope': 'Offline evidence replay and assertion-sensitivity testing; not production-bytecode mutation or code coverage.',
              'controls': [], 'referenceControls': [], 'authorizationControls': [], 'upgradeControls': [], 'mutations': []}
    for branch in archive.report.get('referenceBranches', []):
        require(branch['status'] == 'passed' and branch['restored'], 'reference branch did not pass and restore')
        require(len(branch['rows']) == len(branch['swaps']), 'reference branch inventory mismatch')
        for row, s in zip(branch['rows'], branch['swaps']):
            require(s['transactionHash'] == row['referenceTransaction'] and s['request']['amountIn'] == int(row['amountIn']),
                    'reference transaction binding mismatch')
            context = archive.context(s, branch)
            hops = [words(l['data']) for l in context['tx']['receipt']['logs']
                    if l['topics'] and l['topics'][0] == cast('keccak', HOP)]
            require(len(hops) == 1 and hops[0][4] == int(row['amountOut']), 'reference actual output mismatch')
            archive.replay(context)
            result['referenceControls'].append({'scenario': branch['scenario'], 'instruction': row['instruction'], 'status': 'passed'})
    for case in archive.config['scenarios']:
        if case['mutation'] != 'gas_adjacent': continue
        pair = [s for s in archive.report['swaps'] if s['scenario'] == case['id']]
        require(len(pair) == 2 and pair[0]['expectedError'] == 'InsufficientQuoteGas()'
                and pair[1]['expectedError'] is None, 'gas threshold mined pair missing')
        require(pair[0]['expectations']['gasAdjacent'] == pair[1]['expectations']['gasAdjacent'],
                'gas threshold pair witnesses differ')
        a, b = archive.context(pair[0]), archive.context(pair[1])
        require(b['nonce'] == a['nonce'] + 1 and a['tx']['transaction']['input'] == b['tx']['transaction']['input'],
                'gas threshold pair changed calldata or nonce sequence')
    for i, s in enumerate(archive.report['swaps']):
        if s.get('sequentialOracle') is not None:
            require(any(b['scenario'] == s['scenario'] and b['rows'] == s['sequentialOracle']
                        for b in archive.report.get('referenceBranches', [])), 'sequential reference branch missing')
        archive.replay(archive.context(s))
        result['controls'].append({'swapIndex': i, 'scenario': s['scenario'], 'status': 'passed'})
    for name, context, mutate, expected_reason in mutations(archive):
        mutate(context)
        item = {'name': name, 'scenario': context['swap']['scenario'], 'status': 'survived'}
        try:
            archive.replay(context)
        except (RuntimeError, AssertionError) as error:
            item.update(status='detected' if expected_reason in str(error) else 'unexpected-rejection', error=str(error))
        except Exception as error:
            item.update(status='harness-error', error=type(error).__name__ + ': ' + str(error))
        result['mutations'].append(item)
    auth_records = archive.report.get('authorizationChecks', [])
    for case in archive.config['scenarios']:
        if case['mutation'] != 'authorization': continue
        records = [a for a in auth_records if a['scenario'] == case['id']]
        require([a['label'] for a in records] == authorization.LABELS[case['authorization']],
                'authorization evidence inventory mismatch')
        for a in records:
            tx = next(t for t in archive.report['transactions'] if t['scenario'] == a['scenario']
                      and t['receipt']['transactionHash'] == a['transactionHash'])
            authorization.verify(a, tx, cast('calldata', 'Unauthorized()'))
            result['authorizationControls'].append({'scenario': a['scenario'], 'label': a['label'], 'status': 'passed'})
    require(len(result['authorizationControls']) == len(auth_records), 'unexpected authorization evidence')
    first = next(a for a in auth_records if a['scenario'] == 'auth-router-outsider')
    tx = next(t for t in archive.report['transactions'] if t['scenario'] == first['scenario']
              and t['receipt']['transactionHash'] == first['transactionHash'])
    def change_control(a, t):
        key = next(k for k in a['controlAfter'] if ':paused():' in k)
        a['controlAfter'][key] = packed([1])
    def leak(a, t): a['after']['tokenBalances'][0]['balance'] = str(int(a['after']['tokenBalances'][0]['balance']) + 1)
    auth_faults = [
        ('auth-governance-state-changed', change_control, 'governance state'),
        ('auth-funds-leak', leak, 'business state'),
        ('auth-wrong-revert', lambda a,t: t['trace'].__setitem__('output', '0x12345678'), 'exact revert'),
        ('auth-wrong-caller', lambda a,t: t['transaction'].__setitem__('from', OTHER), 'intent mismatch'),
        ('auth-failed-nonce', lambda a,t: a.__setitem__('nonceAfter', 0), 'nonce mismatch'),
        ('auth-retained-log', lambda a,t: t['receipt']['logs'].append({'data':'0x'}), 'retained logs'),
        ('auth-success-accepted', lambda a,t: t['receipt'].__setitem__('status','0x1'), 'did not revert'),
    ]
    for name, mutate, reason in auth_faults:
        a, t = copy.deepcopy(first), copy.deepcopy(tx)
        mutate(a, t)
        item = {'name': name, 'scenario': a['scenario'], 'status': 'survived'}
        try: authorization.verify(a, t, cast('calldata', 'Unauthorized()'))
        except (RuntimeError, AssertionError) as error:
            item.update(status='detected' if reason in str(error) else 'unexpected-rejection', error=str(error))
        except Exception as error:
            item.update(status='harness-error', error=str(error))
        result['mutations'].append(item)
    upgrade_records = archive.report.get('upgradeChecks', [])
    for case in archive.config['scenarios']:
        if case['mutation'] != 'upgrade': continue
        records = [a for a in upgrade_records if a['scenario'] == case['id']]
        expected_errors = (['E2EInitializationRejected()'] if case['upgrade'].endswith('init-revert') else
                           ['UpgradeRequiresPause()'] if case['upgrade'] == 'router-requires-pause' else []) + [None]
        require([a['error'] for a in records] == expected_errors, 'upgrade evidence inventory mismatch')
        for a in records:
            tx = next(t for t in archive.report['transactions'] if t['scenario'] == a['scenario']
                      and t['receipt']['transactionHash'] == a['transactionHash'])
            upgrades.verify(a, tx, lambda signature,*args: cast('calldata',signature,*map(str,args)), lambda data: cast('keccak',data))
            result['upgradeControls'].append({'scenario':a['scenario'],'error':a['error'],'status':'passed'})
    require(len(result['upgradeControls']) == len(upgrade_records), 'unexpected upgrade evidence')
    def upgrade_select(case, failed=False):
        a = next(a for a in upgrade_records if a['scenario']==case and bool(a['error'])==failed)
        t = next(t for t in archive.report['transactions'] if t['scenario']==case and t['receipt']['transactionHash']==a['transactionHash'])
        return copy.deepcopy(a),copy.deepcopy(t)
    def lost_state(a,t): a['controlAfter']['historicalFee'] = '0x'
    def no_impl(a,t): a['controlAfter'][a['proxy']+':implementation'] = a['controlBefore'][a['proxy']+':implementation']
    def no_version(a,t):
        key=a['router']+':executionVersion():()';a['controlAfter'][key]=a['controlBefore'][key]
    def no_init(a,t):
        for n in flatten(t['trace']):
            n['calls']=[c for c in n.get('calls',[]) if not(c.get('type')=='DELEGATECALL' and c.get('to','').lower()==a['implementation'])]
    upgrade_faults = [('upgrade-lost-fee-state','upgrade-router',False,lost_state,'preserved state'),
        ('upgrade-pointer-not-changed','upgrade-registry',False,no_impl,'preserved state'),
        ('upgrade-old-version-still-valid','upgrade-router',False,no_version,'invalidate version'),
        ('upgrade-initializer-not-called','upgrade-registry',False,no_init,'initializer call witness'),
        ('upgrade-missing-marker','upgrade-router',False,lambda a,t:a.__setitem__('marker',0),'V2 code'),
        ('upgrade-initialization-not-rolled-back','upgrade-router-init-revert',True,
         lambda a,t:a['controlAfter'].__setitem__('extension',upgrades.word(42)),'preserved state'),
        ('upgrade-failed-operation-consumed','upgrade-registry-init-revert',True,
         lambda a,t:a.__setitem__('operationAfter',[0,1]),'operation state'),
        ('upgrade-success-operation-not-done','upgrade-registry',False,
         lambda a,t:a.__setitem__('operationAfter',[1,0]),'operation state'),
        ('upgrade-wrong-revert','upgrade-router-requires-pause',True,
         lambda a,t:t['trace'].__setitem__('output','0x12345678'),'exact revert'),
        ('upgrade-caller-balance-leak','upgrade-router',False,
         lambda a,t:a['after']['nativeBalances'].__setitem__(a['sender'],a['before']['nativeBalances'][a['sender']]),'observed funds')]
    for name,case,failed,mutate,reason in upgrade_faults:
        a,t=upgrade_select(case,failed); mutate(a,t)
        item={'name':name,'scenario':case,'status':'survived'}
        try: upgrades.verify(a,t,lambda signature,*args:cast('calldata',signature,*map(str,args)),lambda data:cast('keccak',data))
        except (RuntimeError,AssertionError) as error:
            item.update(status='detected' if reason in str(error) else 'unexpected-rejection',error=str(error))
        except Exception as error: item.update(status='harness-error',error=str(error))
        result['mutations'].append(item)
    delay_path = archive.report['governanceProfile']['path']
    require(delay_path in ('deploy-config/mantle-mainnet/default.yaml', 'deploy-config/mantle-sepolia/default.yaml'),
            'invalid delay profile path')
    configured = int(subprocess.check_output(['yq', '.envs.GOVERNANCE_DELAY_SECONDS', str(ROOT / delay_path)], text=True))
    delay.verify_inventory(archive.report, archive.config['scenarios'], configured)
    result['delayControls'] = []
    def delay_tx(a, key):
        matches = [t for t in archive.report['transactions'] if t['scenario'] == a['scenario']
                   and t['receipt']['transactionHash'] == a[key]]
        require(len(matches) == 1, 'delay receipt missing or ambiguous')
        return matches[0]
    abi = lambda signature,*args: cast('calldata',signature,*map(str,args))
    keccak = lambda data: cast('keccak', data)
    for a in archive.report['delayChecks']:
        delay.verify(a, delay_tx(a, 'transactionHash'), delay_tx(a, 'scheduleHash'), abi, keccak)
        result['delayControls'].append({'scenario':a['scenario'], 'label':a['label'], 'status':'passed'})
    for name, scenario, label, mutate, reason in delay.faults():
        a = copy.deepcopy(next(a for a in archive.report['delayChecks'] if a['scenario']==scenario and a['label']==label))
        t, st = copy.deepcopy(delay_tx(a, 'transactionHash')), copy.deepcopy(delay_tx(a, 'scheduleHash'))
        mutate(a,t,st)
        item = {'name':name, 'scenario':scenario, 'status':'survived'}
        try: delay.verify(a,t,st,abi,keccak)
        except (RuntimeError,AssertionError) as error:
            item.update(status='detected' if reason in str(error) else 'unexpected-rejection',error=str(error))
        except Exception as error: item.update(status='harness-error',error=str(error))
        result['mutations'].append(item)
    safe.verify_inventory(archive.report,archive.config['scenarios'],safe.fixtures(ROOT,keccak),abi,keccak)
    result['safeControls']=[]
    for a in archive.report.get('safeChecks',[]):
        safe.verify(a,delay_tx(a,'transactionHash'),abi,keccak)
        result['safeControls'].append({'scenario':a['scenario'],'label':a['label'],'outcome':a['outcome'],'status':'passed'})
    for name,scenario,label,mutate,reason in safe.faults():
        a=copy.deepcopy(next(a for a in archive.report['safeChecks'] if a['scenario']==scenario and a['label']==label))
        t=copy.deepcopy(delay_tx(a,'transactionHash'));mutate(a,t)
        item={'name':name,'scenario':scenario,'status':'survived'}
        try:safe.verify(a,t,abi,keccak)
        except (RuntimeError,AssertionError) as error:
            item.update(status='detected' if reason in str(error) else 'unexpected-rejection',error=str(error))
        except Exception as error:item.update(status='harness-error',error=str(error))
        result['mutations'].append(item)
    result['passed'] = all(m['status'] == 'detected' for m in result['mutations'])
    result['status'] = 'success' if result['passed'] else 'failed'
    result['summary'] = {'controlsPassed': len(result['controls']), 'faultsInjected': len(result['mutations']),
                         'safeControlsPassed': len(result['safeControls']), 'delayControlsPassed': len(result['delayControls']), 'upgradeControlsPassed': len(result['upgradeControls']), 'referenceControlsPassed': len(result['referenceControls']), 'authorizationControlsPassed': len(result['authorizationControls']),
                         'faultsDetected': sum(m['status']=='detected' for m in result['mutations'])}
    output = Path(output); output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(result, indent=2)+'\n')
    print(json.dumps(result['summary']))
    for item in result['mutations']:
        if item['status'] != 'detected': print(item['name'], item['status'], item.get('error',''))
    return 0 if result['passed'] else 1


def assess(path, output):
    path, output = Path(path).resolve(), Path(output).resolve()
    require(path != output, 'assessment output must not overwrite source evidence')
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps({'status': 'running', 'passed': False, 'sourceReport': str(path)}) + '\n')
    try:
        return _assess(path, output)
    except Exception as error:
        output.write_text(json.dumps({'status': 'failed', 'passed': False, 'sourceReport': str(path),
                                      'error': type(error).__name__ + ': ' + str(error)}, indent=2) + '\n')
        print('Assessment failed: ' + str(error))
        return 1


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--report', required=True)
    p.add_argument('--output', required=True)
    args = p.parse_args()
    raise SystemExit(assess(args.report, args.output))
