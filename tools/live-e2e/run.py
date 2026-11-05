#!/usr/bin/env python3
"""Live end-to-end acceptance: aggregator API (quote -> prepare) -> wallet send -> Router receipt -> API projection.

Runs against a deployed API and chain from the repository root; needs `cast` and network access:

    python3 tools/live-e2e/run.py --mode full            # broadcasts small swaps from the test signer
    python3 tools/live-e2e/run.py --mode dry             # quote / prepare / error paths only, no transaction
    python3 tools/live-e2e/run.py --mode full --only agni-fixed --only err-floor-too-high
    python3 tools/live-e2e/run.py --mode full --governance all   # also pause / fee switch / adapter disable

Inputs come from the environment (CI) or from a local PRIVATE_KEY profile (operator machine):

    LIVE_E2E_API          API origin (default: the Sepolia QA deployment)
    LIVE_E2E_RPC          chain RPC (default: https://rpc.sepolia.mantle.xyz)
    LIVE_E2E_PRIVATE_KEY  test signer; when unset the deployer of LIVE_E2E_PROFILE is used
    LIVE_E2E_PROFILE      default deploy-config/mantle-sepolia/local-launch-v2.yaml
    LIVE_E2E_SENDER       dry mode only: the address to prepare for, when no key is available (Ledger)

The API never sees the key. Every broadcast is a small swap paid by the signer; `dry` mode spends nothing.
The matrix is generated from the catalog the API serves (see `build_matrix`); `--cases FILE` appends or
overrides cases by name. A JSON report with every quote, prepared transaction, receipt and projection is
written to deployments/live-e2e/.

`--governance` adds scenarios that change live Router / Registry state through the Timelock and the
operator Safe and restore it afterwards (pause and unpause, a 5 bps SPOT fee policy, disabling and
re-enabling one adapter). They need the signer to be the sole owner of both Safes of the profile, as on
the Sepolia QA deployment, and must be coordinated with whoever else uses that environment.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

API = os.environ.get('LIVE_E2E_API', 'https://aggregator-api-sepolia-qa8.qa4.gomantle.org').rstrip('/')
RPC = os.environ.get('LIVE_E2E_RPC', 'https://rpc.sepolia.mantle.xyz')
PROFILE = os.environ.get('LIVE_E2E_PROFILE', 'deploy-config/mantle-sepolia/local-launch-v2.yaml')
NATIVE = '0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
SWAP_SETTLED_SIG = ('SwapSettled(bytes32,address,address,(bytes32,bytes32,address,address,address,address,'
                    'uint256,bytes32,address,uint256,uint256,uint256))')
ADAPTER_ENTRY = '(address,address,uint8,uint32,bool,bytes32,bytes32,bytes32)'
HOP_EXECUTED_SIG = 'HopExecuted(uint16,uint8,uint16,uint256,uint256)'
SWAP_SIG = 'swap((address,address,uint256,uint256,address,uint256,bytes32,bytes32),bytes)'
SAFE_EXEC_SIG = 'execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)'
ZERO_ADDRESS = '0x' + '0' * 40
ZERO_WORD = '0x' + '0' * 64
GOVERNANCE_SCENARIOS = ('pause', 'fee', 'adapter')
DEADLINE_SEC = 900  # the API refuses prepare deadlines more than 20 minutes out
LAST_HEADERS = {}   # response headers of the last api() call
LAST_CALL = {}      # attempts, elapsed seconds and request id of the last api() call
API_RETRIES = []    # every retried api() call of the run, with its reason and delay-locating headers
# Pairs known to route on the Sepolia mirror for a single source at 0.001 MNT; the matrix probes these first and
# falls back to any catalog token that routes for the source.
PREFERRED_OUT = {
    'agni-v3': ['USDC', 'USDT'], 'fluxion-v3': ['USD1', 'WETH'], 'fusionx-v3': ['USDT', 'USDC'],
    'merchantmoe-classic': ['MOE'], 'merchantmoe-lb-2.2': ['USDT', 'USDC'], 'oku-v3': ['USDC'],
}
# A source without an MNT market, such as Mantle PropAMM (WETH/USDT on Sepolia), is tested from a stablecoin the
# signer holds after the native cases: 0.1 of a 6-decimal token.
ERC20_INPUTS = ['USDT', 'USDC']
ERC20_AMOUNT = '100000'
JIT_QUOTE_AMOUNT = '100000000'  # 100 of a 6-decimal stablecoin, where a JIT leg usually pays for its extra gas
JIT_NATIVE_AMOUNT = '50000000000000000000'  # 50 MNT: large enough that the solver routes WETH through a JIT candidate
JIT_FUND_NATIVE = '15000000000000000000'  # 15 MNT of stablecoin, above the ~5 units where a one-leg JIT route appears
SIZES_FULL = ['100000000000000', '1000000000000000', '10000000000000000']          # 0.0001, 0.001, 0.01 MNT
SIZES_DRY = ['100000000000000', '1000000000000000', '1000000000000000000', '10000000000000000000']  # up to 10 MNT


class Fail(Exception):
    pass


# ---------------------------------------------------------------- transport


def _retry(method, path, attempt, reason, started, wait, request_id):
    """Log a retried API call: a silent retry once delayed a quote-bound request past the quote's expiry."""
    located = {h: LAST_HEADERS.get(h) for h in ('req-cost-time', 'x-envoy-upstream-service-time') if LAST_HEADERS.get(h)}
    entry = {'method': method, 'path': path.split('?')[0], 'attempt': attempt + 1, 'reason': reason, 'requestId': request_id,
             'secondsSinceFirstSend': round(time.time() - started, 1), 'nextInSeconds': wait,
             'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), **located}
    API_RETRIES.append(entry)
    print(f'    RETRY {method} {entry["path"]} attempt {entry["attempt"]}: {reason}; {entry["secondsSinceFirstSend"]}s since '
          f'the first send, next in {wait}s (X-Request-ID {request_id}{"".join(f", {k} {v}" for k, v in located.items())})',
          flush=True)


def api(method, path, body=None):
    """One API call with Retry-After aware retries; a non-JSON body (gateway page, empty 429) is reported, not raised.
    Every retry is logged and kept in API_RETRIES; LAST_CALL records the attempts and elapsed time of the last call."""
    data = json.dumps(body).encode() if body is not None else None
    started = time.time()
    for attempt in range(6):
        request_id = f'live-e2e-{int(time.time() * 1000)}'
        req = urllib.request.Request(API + path, data=data, method=method, headers={
            'content-type': 'application/json', 'X-Request-ID': request_id})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                status, raw, retry_after = r.status, r.read().decode(), None
                LAST_HEADERS.clear(); LAST_HEADERS.update({k.lower(): v for k, v in r.headers.items()})
        except urllib.error.HTTPError as e:
            status, raw, retry_after = e.code, e.read().decode(), e.headers.get('Retry-After')
            LAST_HEADERS.clear(); LAST_HEADERS.update({k.lower(): v for k, v in e.headers.items()})
        except (urllib.error.URLError, OSError) as e:  # TLS EOF, reset, DNS hiccup: transient, retry
            LAST_HEADERS.clear()
            if attempt == 5:
                raise
            _retry(method, path, attempt, f'{type(e).__name__}: {str(e)[:120]}', started, 10 * (attempt + 1), request_id)
            time.sleep(10 * (attempt + 1))
            continue
        try:
            parsed = json.loads(raw) if raw.strip() else {}
        except json.JSONDecodeError:
            parsed = {'reason': 'NON_JSON', 'message': raw[:200]}
        # 503 ENTRY_UNAVAILABLE is the API's answer while the Router is paused, not a transient fault: never retry it.
        if status in (429, 502, 503, 504) and attempt < 5 and parsed.get('reason') != 'ENTRY_UNAVAILABLE':
            wait = min(60, int(retry_after or 10))
            _retry(method, path, attempt, f'HTTP {status} {parsed.get("reason") or ("empty body" if not raw.strip() else "")}'.strip(),
                   started, wait, request_id)
            time.sleep(wait)
            continue
        break
    LAST_CALL.clear()
    LAST_CALL.update({'attempts': attempt + 1, 'seconds': round(time.time() - started, 1), 'requestId': request_id})
    return status, parsed


def cast(*args, timeout=180):
    """Run cast; read-only subcommands retry transient transport errors (TLS, connect, 5xx) a few times."""
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(('ETH_', 'FOUNDRY_'))}
    read_only = args[0] in ('call', 'estimate', 'chain-id', 'block', 'receipt', 'code', 'nonce', 'tx')
    for attempt in range(4):
        out = subprocess.run(['cast', *args], text=True, capture_output=True, timeout=timeout, env=env)
        if not out.returncode:
            return out.stdout.strip()
        msg = (out.stderr.strip() or out.stdout.strip())[-600:]
        transient = any(s in msg.lower() for s in ('tls handshake', 'error sending request', 'connect', 'timed out', '502', '503', '504'))
        if read_only and transient and 'revert' not in msg.lower() and attempt < 3:
            time.sleep(5 * (attempt + 1))
            continue
        raise Fail(f'cast {args[0]} failed: {msg}')


def call(to, sig, *args, block=None):
    extra = ['--block', str(block)] if block else []
    return cast('call', '--rpc-url', RPC, *extra, to, sig, *map(str, args))


def load_profile():
    """The JSON-style deploy profile, or {} when it is not on this machine (CI uses the environment instead)."""
    if not os.path.exists(PROFILE):
        return {}
    text = re.sub(r'^\s*#.*$', '', open(PROFILE).read(), flags=re.M)
    return json.loads(text)


def load_signer(mode='full'):
    key = os.environ.get('LIVE_E2E_PRIVATE_KEY')
    if key:
        return cast('wallet', 'address', key), key
    # dry mode never signs: an address is enough (e.g. a Ledger deployer on mainnet).
    if mode == 'dry' and os.environ.get('LIVE_E2E_SENDER'):
        return os.environ['LIVE_E2E_SENDER'], None
    w = load_profile().get('wallets', {}).get('deployer')
    if not w or w['type'] != 'PRIVATE_KEY':
        raise Fail('the live e2e signer must be a PRIVATE_KEY testnet profile or LIVE_E2E_PRIVATE_KEY')
    return w['sender'], w['privateKey']


def wait_receipt(tx_hash, timeout=300):
    """Poll for a receipt. A load-balanced RPC can answer null for a mined transaction for a few
    seconds, so a null or failed lookup is retried rather than treated as a failed send."""
    t0 = time.time()
    while True:
        try:
            out = cast('receipt', '--rpc-url', RPC, '--json', tx_hash, timeout=60)
            if out and out != 'null':
                return json.loads(out)
        except Fail:
            pass
        if time.time() - t0 > timeout:
            raise Fail(f'no receipt for {tx_hash} after {timeout}s')
        time.sleep(3)


GAS_HEADROOM = 1.3


def gas_with_headroom(sender, prepared, quote_estimate=None):
    """What a wallet should do when prepare leaves gasLimit at 0: estimate, then add headroom. An exact
    estimate is not enough: if the pool moves between estimate and inclusion the swap can cost more
    (seen on Sepolia: an LB swap ran out of gas on the final payout with the bare estimate)."""
    args = ['estimate', '--rpc-url', RPC, '--from', sender, prepared['to'], prepared['calldata']]
    if int(prepared.get('value') or 0):
        args += ['--value', str(prepared['value'])]
    estimate = int(cast(*args))
    return str(max(int(estimate * GAS_HEADROOM), int(quote_estimate or 0)))


def diagnose_revert(receipt, prepared, sender):
    """For a reverted swap: the gas limit it was sent with, and the revert reported when the same call
    is replayed on top of the parent block (approximate: earlier transactions in the block are skipped)."""
    out = {'gasUsed': int(receipt['gasUsed'], 16)}
    try:
        out['gasLimit'] = int(cast('tx', '--rpc-url', RPC, receipt['transactionHash'], 'gas'))
    except Fail:
        pass
    args = ['call', '--rpc-url', RPC, '--from', sender, '--block', str(int(receipt['blockNumber'], 16) - 1), prepared['to'], prepared['calldata']]
    if int(prepared.get('value') or 0):
        args += ['--value', str(prepared['value'])]
    try:
        cast(*args)
        out['replayAtParent'] = 'succeeds (suspect out of gas or a same-block price move)'
    except Fail as e:
        out['replayAtParent'] = str(e)[-200:]
    return out


def send(key, to, data, value='0', gas=None):
    """Broadcast once (--async returns the hash as soon as the node accepts it), then wait for the
    receipt separately, so an RPC hiccup while waiting never causes a second broadcast."""
    args = ['send', '--rpc-url', RPC, '--private-key', key, '--async', to, data]
    if int(value):
        args += ['--value', value]
    if gas:
        args += ['--gas-limit', gas]
    tx_hash = cast(*args, timeout=120).split()[-1]
    if not re.fullmatch(r'0x[0-9a-fA-F]{64}', tx_hash):
        raise Fail(f'cast send returned no transaction hash: {tx_hash[:200]}')
    return wait_receipt(tx_hash)


# ---------------------------------------------------------------- decoding


def word(hexdata, i):
    return hexdata[2 + 64 * i: 2 + 64 * (i + 1)]


def decode_settled(receipt, topic0):
    logs = [l for l in receipt['logs'] if l['topics'][0].lower() == topic0]
    if len(logs) != 1:
        raise Fail(f'expected 1 SwapSettled log, found {len(logs)}')
    l = logs[0]
    d = l['data']
    return {
        'logIndex': int(l['logIndex'], 16), 'routeHash': l['topics'][1], 'payer': '0x' + l['topics'][2][-40:],
        'recipient': '0x' + l['topics'][3][-40:], 'executionVersion': '0x' + word(d, 0),
        'tokenIn': '0x' + word(d, 4)[-40:], 'tokenOut': '0x' + word(d, 5)[-40:], 'amountIn': int(word(d, 6), 16),
        'feePolicyHash': '0x' + word(d, 7), 'feeToken': '0x' + word(d, 8)[-40:], 'gross': int(word(d, 9), 16),
        'fee': int(word(d, 10), 16), 'net': int(word(d, 11), 16),
    }


def decode_hops(receipt, topic0):
    """Every HopExecuted (no indexed fields) in instruction order: which candidate the Engine actually used."""
    hops = []
    for l in receipt['logs']:
        if l['topics'][0].lower() != topic0:
            continue
        d = l['data']
        hops.append({'instruction': int(word(d, 0), 16), 'candidate': int(word(d, 1), 16), 'adapterId': int(word(d, 2), 16),
                     'amountIn': int(word(d, 3), 16), 'amountOut': int(word(d, 4), 16)})
    return hops


def encode_jit_route(token_in, token_out, candidates, min_improvement_bps=0):
    """Route format v1, one JIT_SWAP instruction token 0 -> token 1 over the whole input.

    candidates: [{'adapterId': int, 'payload': hex-without-0x}], candidate 0 is the baseline the Engine compares against.
    Layout (RouteDecoder): 01 | nt | ns | ni u16 | tokens | slotTokens | per instruction: opcode inputMode outputSlot
    payloadLen u16 inputSlot amountMode bps u16 | payload = baseline candidate, count u8, candidates, minImprovementBps u16;
    candidate = adapterId u16, len u16, data.
    """
    def u8(x): return '%02x' % x
    def u16(x): return '%04x' % x
    def cand(c): return u16(c['adapterId']) + u16(len(c['payload']) // 2) + c['payload']
    payload = cand(candidates[0]) + u8(len(candidates) - 1) + ''.join(cand(c) for c in candidates[1:]) + u16(min_improvement_bps)
    instruction = u8(1) + u8(0) + u8(1) + u16(len(payload) // 2) + u8(0) + u8(0) + u16(0) + payload
    return '0x01' + u8(2) + u8(2) + u16(1) + token_in[2:].lower() + token_out[2:].lower() + u8(0) + u8(1) + instruction


def estimate_reverts(ctx, prepared):
    """Run estimateGas for a prepared transaction; (reverted, message)."""
    est = ['estimate', '--rpc-url', RPC, '--from', ctx['sender'], prepared['to'], prepared['calldata']]
    if int(prepared.get('value') or 0):
        est += ['--value', str(prepared['value'])]
    try:
        cast(*est)
        return False, 'estimateGas succeeded'
    except Fail as e:
        return True, str(e)[-400:]


def expect_revert(ctx, prepared, selector, what, checks):
    """The transaction must be refused by the node; the exact custom error is reported as WARN if it is not visible."""
    reverted, msg = estimate_reverts(ctx, prepared)
    expect(reverted, f'{what}: estimateGas reverted', checks)
    warn(selector[2:].lower() in msg.lower(), f'{what}: revert carries {selector} ({msg[-120:]})', checks)
    return msg


def as_list(v):
    return v if isinstance(v, list) else [v]


def is_single_jit(quote):
    """The solver's route is exactly one leg, and that leg is a JIT instruction."""
    legs = quote.get('legs', [])
    return len(legs) == 1 and bool(legs[0].get('jit'))


def past(rfc3339):
    """Whether an API timestamp such as 2026-10-30T07:21:10.777453755Z is already behind the local clock."""
    if not rfc3339:
        return False
    m = re.match(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?Z$', rfc3339)
    if not m:
        return False
    at = datetime.fromisoformat(m.group(1)).replace(tzinfo=timezone.utc)
    at += timedelta(microseconds=int((m.group(2) or '0')[:6].ljust(6, '0')))
    return datetime.now(timezone.utc) > at


def expect(cond, msg, checks):
    checks.append(('PASS' if cond else 'FAIL', msg))
    if not cond:
        raise Fail(msg)


def info(msg, checks):
    checks.append(('INFO', msg))


def warn(cond, msg, checks):
    """A finding worth reporting that does not fail the case (model parity, latency)."""
    checks.append(('PASS' if cond else 'WARN', msg))


# ---------------------------------------------------------------- matrix


def build_matrix(ctx, mode):
    """One block of cases per source plus cross-source, error and timing cases. Pairs are discovered from
    the served catalog so the matrix follows the mirror as pools come and go."""
    sym = ctx['symbols']
    sources = list(ctx['sources'])
    cases = []

    def native_to(source, out_symbol, size, jit, name):
        return {'name': name, 'tokenIn': NATIVE, 'tokenOut': sym[out_symbol], 'amountIn': size, 'source': source,
                'constraints': {'allowJit': jit, 'excludedSources': [s for s in sources if s != source]},
                'expectSources': [source]}

    deferred = []
    cases.append({'name': 'best-route-native-usdc', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
                  'constraints': {'allowJit': False}})
    for source in sources:
        tag = source.replace('merchantmoe-', 'moe-').replace('-v3', '').replace('-2.2', '')
        out = ctx['pairs'].get(source)
        erc20 = ctx.get('erc20Pairs', {}).get(source)
        if not out and erc20:
            # Runs after the native blocks, which leave the signer holding the input stablecoin.
            deferred.append((source, tag, erc20))
            continue
        if not out:
            cases.append({'name': f'{tag}-no-pair', 'kind': 'skip', 'note': 'no routable MNT or stablecoin pair found for this source'})
            continue
        cases.append(native_to(source, out, '1000000000000000', False, f'{tag}-fixed'))
        cases.append(native_to(source, out, '1000000000000000', True, f'{tag}-jit'))
        for size in (SIZES_DRY if mode == 'dry' else SIZES_FULL):
            if size == '1000000000000000':
                continue
            c = native_to(source, out, size, False, f'{tag}-size-{size}')
            c['kind'] = 'quote-only' if mode == 'dry' else 'swap-or-noroute'
            cases.append(c)
        # Round trip: spend half of what the fixed case delivered, back to native MNT through the same source.
        cases.append({'name': f'{tag}-erc20-to-native', 'tokenIn': sym[out], 'tokenOut': NATIVE, 'amountFrom': (f'{tag}-fixed', 0.5),
                      'source': source, 'kind': 'swap-or-noroute',
                      'constraints': {'allowJit': False, 'excludedSources': [s for s in sources if s != source]}, 'expectSources': [source]})
        # ERC20 -> ERC20 through one source only (stable pairs exist on the V3 and LB mirrors, not everywhere).
        cases.append({'name': f'{tag}-erc20-to-erc20', 'tokenIn': sym['USDC'], 'tokenOut': sym['USDT'], 'amountIn': '100000',
                      'source': source, 'kind': 'swap-or-noroute',
                      'constraints': {'allowJit': False, 'excludedSources': [s for s in sources if s != source]}, 'expectSources': [source]})
    for source, tag, (token_in, token_out) in deferred:
        only = [s for s in sources if s != source]
        # Fixed: with JIT off the solver uses the source as an ordinary pool, so it can route alone.
        cases.append({'name': f'{tag}-erc20-fixed', 'tokenIn': sym[token_in], 'tokenOut': sym[token_out],
                      'amountIn': ERC20_AMOUNT, 'source': source, 'constraints': {'allowJit': False, 'excludedSources': only},
                      'expectSources': [source]})
        # JIT allowed: a JIT leg needs a same-pair AMM baseline, so no source is excluded. Whether the solver emits a JIT
        # leg depends on the maker's price and on gas against the gain, so only its candidate source is asserted.
        cases.append({'name': f'{tag}-erc20-jit', 'tokenIn': sym[token_in], 'tokenOut': sym[token_out], 'amountIn': ERC20_AMOUNT,
                      'source': source, 'kind': 'swap-or-noroute', 'constraints': {'allowJit': True}, 'jitSourceIfAny': source})
        # At 100 units the JIT gain usually pays for its extra quotes; quoted only, as the signer holds a few units.
        cases.append({'name': f'{tag}-jit-large-quote', 'tokenIn': sym[token_in], 'tokenOut': sym[token_out],
                      'amountIn': JIT_QUOTE_AMOUNT, 'source': source, 'kind': 'quote-only', 'constraints': {'allowJit': True},
                      'jitSourceIfAny': source})
        cases.append({'name': f'{tag}-erc20-back', 'tokenIn': sym[token_out], 'tokenOut': sym[token_in],
                      'amountFrom': (f'{tag}-erc20-fixed', 0.5), 'source': source, 'kind': 'swap-or-noroute',
                      'constraints': {'allowJit': False, 'excludedSources': only}, 'expectSources': [source]})
    # A route the solver itself builds with a JIT instruction, executed end to end. Only JIT-capable sources (PropAMM)
    # are candidates; whether the solver emits the JIT leg depends on the maker's price, so only its candidate is asserted.
    jit_sources = [s for s in sources if 'propamm' in ctx.get('models', {}).get(s, '').lower().replace('-', '').replace('_', '')]
    if jit_sources and 'WETH' in sym:
        cases.append({'name': 'backend-jit-native-weth', 'tokenIn': NATIVE, 'tokenOut': sym['WETH'], 'amountIn': JIT_NATIVE_AMOUNT,
                      'constraints': {'allowJit': True}, 'jitSourceIfAny': jit_sources, 'warnWithoutJit': True})
    # The single-hop form: the JIT source's own pair, re-quoted until the route is exactly one JIT leg, then settled.
    single = next(((src, ctx['erc20Pairs'][src]) for src in jit_sources if src in ctx.get('erc20Pairs', {})), None)
    if single:
        src, (token_in, token_out) = single
        cases.append({'name': 'backend-jit-fund-single', 'tokenIn': NATIVE, 'tokenOut': sym[token_in], 'amountIn': JIT_FUND_NATIVE,
                      'constraints': {'allowJit': False}})
        cases.append({'name': 'backend-jit-single-hop', 'tokenIn': sym[token_in], 'tokenOut': sym[token_out],
                      'amountFrom': ('backend-jit-fund-single', 1.0), 'constraints': {'allowJit': True}, 'jitSourceIfAny': [src],
                      'awaitSingleJit': {'attempts': 30, 'intervalSeconds': 10}})
    cases += [
        {'name': 'multi-source-jit-native-usdc', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '2000000000000000000',
         'constraints': {'allowJit': True}},
        {'name': 'max-hops-1', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'constraints': {'allowJit': False, 'maxHops': 1}, 'expectMaxLegs': 1, 'kind': 'swap-or-noroute'},
        {'name': 'erc20-in-usdc-usdt', 'tokenIn': sym['USDC'], 'tokenOut': sym['USDT'], 'amountIn': '200000', 'constraints': {'allowJit': True}},
        {'name': 'erc20-in-native-out', 'tokenIn': sym['USDC'], 'tokenOut': NATIVE, 'amountIn': '200000', 'constraints': {'allowJit': True}},
        {'name': 'recipient-differs', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'recipient': ctx['altRecipient'], 'constraints': {'allowJit': False}},
        {'name': 'prepare-twice-same-quote', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'constraints': {'allowJit': False}, 'kind': 'prepare-twice'},
        {'name': 'err-no-route', 'kind': 'quote-error', 'tokenIn': NATIVE, 'tokenOut': sym.get('MOE', sym['USDC']), 'amountIn': '1000000000000000',
         'constraints': {'excludedSources': sources}, 'expectStatus': 422, 'expectReason': 'NO_ROUTE'},
        {'name': 'err-same-asset', 'kind': 'quote-error', 'tokenIn': sym['USDC'], 'tokenOut': sym['USDC'], 'amountIn': '1000000',
         'expectStatus': 400, 'expectReason': ['INVALID_INTENT', 'VALIDATOR']},
        {'name': 'err-zero-amount', 'kind': 'quote-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '0',
         'expectStatus': 400, 'expectReason': ['INVALID_INTENT', 'VALIDATOR']},
        {'name': 'err-unknown-token', 'kind': 'quote-error', 'tokenIn': NATIVE, 'tokenOut': '0x000000000000000000000000000000000000dead', 'amountIn': '1000000000000000',
         'expectStatus': [400, 422], 'expectReason': ['INVALID_INTENT', 'NO_ROUTE']},
        {'name': 'err-unknown-quote', 'kind': 'prepare-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'quoteIdOverride': '00000000-0000-4000-8000-000000000000', 'expectStatus': 404, 'expectReason': 'QUOTE_NOT_FOUND'},
        {'name': 'err-floor-too-high', 'kind': 'prepare-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'minNetOutFactor': 3, 'expectStatus': 422, 'expectReason': 'REPLAY_REVERTED'},
        {'name': 'err-floor-and-slippage', 'kind': 'prepare-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'minNetOutFactor': 0.9, 'slippageBps': 100, 'bothFloors': True, 'expectStatus': 400, 'expectReason': ['VALIDATOR', 'INVALID_INTENT']},
        {'name': 'err-deadline-past', 'kind': 'prepare-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'deadlineOffsetSec': -600, 'expectStatus': [400, 422], 'expectReason': ['VALIDATOR', 'INVALID_INTENT', 'REPLAY_REVERTED']},
        {'name': 'err-deadline-too-far', 'kind': 'prepare-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'deadlineOffsetSec': 2 * 3600, 'expectStatus': [400, 422], 'expectReason': ['VALIDATOR', 'INVALID_INTENT']},
        {'name': 'quote-get-no-store', 'kind': 'quote-get', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000'},
        {'name': 'err-recipient-router', 'kind': 'prepare-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'recipient': ctx['router'], 'expectStatus': [400, 422], 'expectReason': ['INVALID_INTENT', 'VALIDATOR', 'REPLAY_REVERTED']},
        {'name': 'err-allowance-missing', 'kind': 'prepare-error', 'tokenIn': sym['USDT'], 'tokenOut': sym['USDC'], 'amountIn': '50000000',
         'skipApprove': True, 'expectStatus': 412, 'expectReason': 'AUTHORIZATION_MISSING'},
        {'name': 'err-expired-quote', 'kind': 'prepare-error', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'sleepBeforePrepare': 80, 'expectStatus': [404, 409], 'expectReason': ['QUOTE_NOT_FOUND', 'REQUOTE_REQUIRED']},
        {'name': 'send-after-prepared-until', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'constraints': {'allowJit': False}, 'sleepBeforeSend': 45},
        {'name': 'send-after-tx-deadline', 'kind': 'send-revert', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'], 'amountIn': '1000000000000000',
         'constraints': {'allowJit': False}, 'deadlineOffsetSec': 60, 'sleepBeforeSend': 75},
        # Routing shapes beyond one hop and the Engine's JIT path, which the solver has not emitted so far.
        {'name': 'multi-hop-usdc-moe', 'tokenIn': sym['USDC'], 'tokenOut': sym.get('MOE', sym['USDT']), 'amountIn': '200000',
         'constraints': {'allowJit': False}, 'kind': 'swap-or-noroute', 'expectMinLegs': 2},
        {'name': 'jit-direct-native', 'kind': 'jit-direct', 'tokenIn': NATIVE, 'amountIn': '1000000000000000'},
        {'name': 'concurrent-3-sends', 'kind': 'concurrent', 'tokenIn': NATIVE, 'tokenOut': sym['USDC'],
         'amounts': ['1000000000000000', '1100000000000000', '1200000000000000']},
        # Catalog served by the API against the chain it describes.
        {'name': 'consistency-sources-vs-registry', 'kind': 'sources-vs-registry'},
        {'name': 'consistency-tokens-vs-chain', 'kind': 'tokens-vs-chain'},
        {'name': 'consistency-system-info', 'kind': 'system-info'},
        {'name': 'projection-list-and-history', 'kind': 'projection-list'},
        {'name': 'projection-pagination', 'kind': 'projection-pagination'},
    ]
    for scenario in ctx.get('governance', ()):
        cases.append({'name': f'governance-{scenario}', 'kind': f'governance-{scenario}'})
    return cases


def discover_pairs(ctx):
    """For each source find a catalog token MNT routes to with that source alone (preferred symbols first)."""
    pairs = {}
    sources = list(ctx['sources'])
    for source in sources:
        candidates = PREFERRED_OUT.get(source, []) + [s for s in ctx['symbols'] if s not in ('MNT', 'WMNT')]
        for symbol in candidates:
            if symbol not in ctx['symbols']:
                continue
            st, b = api('POST', '/v1/quote', {'intent': {'chainId': ctx['chainId'], 'tokenIn': NATIVE, 'tokenOut': ctx['symbols'][symbol],
                                                      'amountIn': '1000000000000000',
                                                      'constraints': {'allowJit': False, 'excludedSources': [s for s in sources if s != source]}}})
            if st == 200:
                pairs[source] = symbol
                break
    return pairs


def discover_erc20_pairs(ctx):
    """For each source without an MNT pair, find a stablecoin -> catalog token pair it routes alone."""
    pairs = {}
    sources = list(ctx['sources'])
    for source in sources:
        if source in ctx['pairs']:
            continue
        for token_in in ERC20_INPUTS:
            if token_in not in ctx['symbols']:
                continue
            outs = [s for s in ctx['symbols'] if s not in ('MNT', 'WMNT', token_in)]
            found = next((out for out in outs if api('POST', '/v1/quote', {'intent': {
                'chainId': ctx['chainId'], 'tokenIn': ctx['symbols'][token_in], 'tokenOut': ctx['symbols'][out], 'amountIn': ERC20_AMOUNT,
                'constraints': {'allowJit': False, 'excludedSources': [s for s in sources if s != source]}}})[0] == 200), None)
            if found:
                pairs[source] = (token_in, found)
                break
    return pairs


# ---------------------------------------------------------------- on-chain cross-check


def adapter_entry(ctx, adapter_id, fresh=False):
    """AdapterRegistry.getAdapter as a dict (executor, quoter, quoteMode, quoteGasLimit, enabled, ...)."""
    if fresh or adapter_id not in ctx['adapters']:
        raw = call(ctx['registry'], f'getAdapter(uint16){ADAPTER_ENTRY}', adapter_id)
        # cast prints the tuple either on one line "(a, b, ...)" or one field per line; split on both.
        fields = [f for f in re.split(r'[\s,()]+', raw) if f and not f.startswith('[')]  # drops cast's "[5e5]" annotations
        if len(fields) < 5:
            raise Fail(f'unexpected getAdapter output: {raw[:200]}')
        ctx['adapters'][adapter_id] = {'executor': fields[0].lower(), 'quoter': fields[1].lower(), 'quoteMode': int(fields[2]),
                                       'quoteGasLimit': int(fields[3].split('[')[0]), 'enabled': fields[4] == 'true', 'raw': raw}
    return ctx['adapters'][adapter_id]


def empty_payload_model(model):
    """V2 pairs and Mantle PropAMM take no payload: the Venue resolves the market's pool itself."""
    return model == 'univ2' or 'propamm' in model.lower().replace('-', '').replace('_', '')


def leg_payload(ctx, leg, block=None):
    """Adapter payload bytes (without 0x) for one solver leg: V3 fee, LB bin step, nothing for V2 pairs and PropAMM."""
    model = ctx['models'][leg['source']]
    if empty_payload_model(model):
        return ''
    if model == 'lb':
        return '%04x' % int(call(leg['pool'], 'getBinStep()(uint16)', block=block))
    if model == 'univ3':
        return '%06x' % int(call(leg['pool'], 'fee()(uint24)', block=block))
    raise Fail(f'no payload encoding for pool model {model!r} of {leg["source"]}')


def adapter_quote(ctx, leg, block):
    """Ask the registered on-chain Quoter of the leg's source for the same single-leg amount at the snapshot block."""
    quoter = adapter_entry(ctx, ctx['sources'][leg['source']])['quoter']
    payload = '0x' + leg_payload(ctx, leg, block)
    out = call(quoter, 'quoteExactIn(address,address,uint256,bytes)(uint256)', leg['tokenIn'], leg['tokenOut'], leg['amountIn'], payload, block=block)
    return int(out.split()[0])


def quote_single_leg(ctx, token_in, token_out, amount, source):
    """The solver's quote for a pair through one source only, when it is a single leg."""
    st, qb = api('POST', '/v1/quote', {'intent': {'chainId': ctx['chainId'], 'tokenIn': token_in, 'tokenOut': token_out, 'amountIn': amount,
                 'constraints': {'allowJit': False, 'excludedSources': [s for s in ctx['sources'] if s != source]}}})
    if st != 200 or len(qb['quote']['legs']) != 1:
        return None
    return qb['quote']


def wait_projection(ctx, tx, log_index, timeout=420):
    until = time.time() + timeout
    while time.time() < until:
        st, body = api('GET', f'/v1/swaps/{ctx["chainId"]}/{tx}/{log_index}')
        if st == 200:
            return body.get('swap', body)
        time.sleep(10)
    return None


# ---------------------------------------------------------------- one case


def run_case(c, ctx, report, results):
    checks, rec = [], {'case': c['name'], 'kind': c.get('kind', 'swap')}
    report.append(rec)
    if c.get('requotedAfter'):
        info(f're-quoted: the first prepare reached the API after {c["requotedAfter"]}s of transport retries, past the quote expiry',
             checks)
    sender, key, mode = ctx['sender'], ctx['key'], ctx['mode']
    try:
        if c.get('kind') == 'skip':
            rec['status'] = 'SKIP'; rec['note'] = c.get('note'); return
        if c.get('kind') == 'projection-list':
            st, b = api('GET', f'/v1/swaps?chainId={ctx["chainId"]}&payer={sender}&pageSize=50')
            expect(st == 200, f'/v1/swaps list {st}', checks)
            listed = {s['txHash'].lower() for s in b.get('swaps', [])}
            mined = [r['tx'].lower() for r in report if r.get('tx') and r.get('projection')]
            expect(all(t in listed for t in mined[-10:]), f'last {min(10, len(mined))} settled swaps appear in /v1/swaps for payer', checks)
            st, h = api('GET', f'/v1/router/history?chainId={ctx["chainId"]}')
            expect(st == 200, f'/v1/router/history {st}', checks)
            rec['history'] = [(e.get('kind'), e.get('blockNumber')) for e in h.get('events', [])][:10]
            rec['status'] = 'PASS'; return
        special = SPECIAL_KINDS.get(c.get('kind'))
        if special:
            special(c, ctx, report, results, rec, checks)
            rec.setdefault('status', 'PASS'); return

        amount = c.get('amountIn')
        if 'amountFrom' in c:
            src, frac = c['amountFrom']
            got = results.get(src)
            if not got:
                rec['status'] = 'SKIP'; rec['note'] = f'depends on {src} which did not settle'; return
            amount = str(max(1, int(got * frac)))
        rec['amountIn'] = amount
        intent = {'chainId': ctx['chainId'], 'tokenIn': c['tokenIn'], 'tokenOut': c['tokenOut'], 'amountIn': amount,
                  'constraints': c.get('constraints', {})}
        st, qb = api('POST', '/v1/quote', {'intent': intent, 'slippageBps': c.get('quoteSlippageBps', 0)})
        # A JIT leg appears only while the maker's price beats the AMMs by more than the JIT gas, which changes every
        # block. awaitSingleJit re-quotes until the route is one JIT leg, then prepares and sends that same quote.
        wait = c.get('awaitSingleJit')
        if wait:
            used = 1
            while used < wait['attempts'] and st == 200 and not is_single_jit(qb['quote']):
                time.sleep(wait['intervalSeconds'])
                st, qb = api('POST', '/v1/quote', {'intent': intent, 'slippageBps': c.get('quoteSlippageBps', 0)})
                used += 1
            rec['quoteAttempts'] = used
            if st == 200 and not is_single_jit(qb['quote']):
                warn(False, f'no single-leg JIT route within {wait["attempts"]} quotes; settling the AMM route instead', checks)
        rec['quoteStatus'] = st
        if c.get('kind') == 'quote-error':
            expect(st in as_list(c['expectStatus']) and qb.get('reason') in as_list(c['expectReason']),
                   f'quote error {st} {qb.get("reason")} (want {c["expectStatus"]} {c["expectReason"]})', checks)
            rec['status'] = 'PASS'; return
        if c.get('kind') == 'swap-or-noroute' and st == 422 and qb.get('reason') == 'NO_ROUTE':
            info('NO_ROUTE for this pair/size, accepted', checks); rec['status'] = 'PASS'; rec['noRoute'] = True; return
        expect(st == 200, f'quote {st} {qb.get("reason")} {qb.get("message", "")[:120]}', checks)
        q = qb['quote']
        rec['quote'] = {k: q.get(k) for k in ('quoteId', 'routeHash', 'planHash', 'amounts', 'expiresAt', 'gasEstimate', 'priceImpactBps')}
        rec['snapshotBlock'] = q['solve']['blockNumber']
        rec['legs'] = [f"{l['source']}:{l['pool'][:10]}{':jit' if l.get('jit') else ''}" for l in q['legs']]
        if c.get('expectSources'):
            expect(set(l['source'] for l in q['legs']) <= set(c['expectSources']), f'legs only from {c["expectSources"]}', checks)
        if c.get('expectMaxLegs'):
            expect(len(q['legs']) <= c['expectMaxLegs'], f'at most {c["expectMaxLegs"]} legs', checks)
        if c.get('expectMinLegs'):
            warn(len(q['legs']) >= c['expectMinLegs'], f'route has at least {c["expectMinLegs"]} legs ({len(q["legs"])})', checks)
        if c.get('constraints', {}).get('allowJit'):
            info(f'JIT legs emitted by the solver: {sum(1 for l in q["legs"] if l.get("jit"))}', checks)
        if c.get('jitSourceIfAny'):
            jit_sources = sorted({l.get('jitSource') for l in q['legs'] if l.get('jit')})
            allowed = set(as_list(c['jitSourceIfAny']))
            expect(set(jit_sources) <= allowed, f'every JIT leg names one of {sorted(allowed)} as its candidate ({jit_sources})', checks)
        if c.get('warnWithoutJit'):
            # Not a failure: the maker's price decides. A WARN keeps a run without any JIT execution visible.
            warn(any(l.get('jit') for l in q['legs']), 'the solver emitted a JIT leg, so this run executes one', checks)
        expect(q['fee']['policyHash'] == ctx['feePolicyHash'], 'quote fee policy = on-chain SPOT policy', checks)
        expect(int(q['amounts']['netOut']) + int(q['amounts']['protocolFee']) == int(q['amounts']['grossOut']), 'quote gross = fee + net', checks)
        # Single-leg quotes: the solver's pool model must agree with the registered on-chain Quoter at the snapshot block.
        if len(q['legs']) == 1 and q['legs'][0].get('amountIn') and not q['legs'][0].get('jit'):
            try:
                onchain = adapter_quote(ctx, q['legs'][0], q['solve']['blockNumber'])
                rec['adapterQuote'] = onchain
                warn(onchain == int(q['legs'][0]['amountOut']), f'solver leg output {q["legs"][0]["amountOut"]} = on-chain Quoter {onchain} at block {q["solve"]["blockNumber"]}', checks)
            except Exception as e:  # noqa: BLE001 - a cross-check problem must not hide the case result
                info(f'on-chain Quoter cross-check unavailable: {repr(e)[-120:]}', checks)
        if c.get('kind') == 'quote-only':
            rec['status'] = 'PASS'; return

        if c['tokenIn'].lower() != NATIVE and not c.get('skipApprove') and mode == 'full':
            rec['approveTx'] = ensure_allowance(ctx, c['tokenIn'], amount, checks)

        prep = {'quoteId': c.get('quoteIdOverride', q['quoteId']), 'from': sender}
        if 'minNetOutFactor' in c:
            prep['minNetOut'] = str(int(int(q['amounts']['netOut']) * c['minNetOutFactor']))
        if 'minNetOutFactor' not in c or c.get('bothFloors'):
            prep['slippageBps'] = c.get('slippageBps', 100)
        prep['deadline'] = (datetime.now(timezone.utc) + timedelta(seconds=c.get('deadlineOffsetSec', DEADLINE_SEC))).isoformat().replace('+00:00', 'Z')
        if c.get('recipient'):
            prep['recipient'] = c['recipient']
        if c.get('sleepBeforePrepare'):
            time.sleep(c['sleepBeforePrepare'])
        st, pb = api('POST', '/v1/prepare/swap', prep)
        rec['prepareStatus'] = st
        if LAST_CALL.get('attempts', 1) > 1 and not c.get('sleepBeforePrepare') and past(q.get('expiresAt')):
            # Transport retries held the prepare until after the quote expired: the API then rightly answers 409/404.
            # That is a client-side delay, not an API result, so re-quote once; a second delay is an ERROR, not a FAIL.
            delay = LAST_CALL['seconds']
            if not c.get('requotedAfter'):
                report.pop()
                run_case({**c, 'requotedAfter': delay}, ctx, report, results)
                return
            rec['status'] = 'ERROR'
            rec['error'] = f'prepare held {delay}s by transport retries past the quote expiry, twice; see apiRetries'
            return
        if c.get('kind') == 'prepare-error':
            expect(st in as_list(c['expectStatus']) and pb.get('reason') in as_list(c['expectReason']),
                   f'prepare error {st} {pb.get("reason")} {pb.get("message", "")[:100]} (want {c["expectStatus"]} {c["expectReason"]})', checks)
            rec['status'] = 'PASS'; return
        if mode == 'dry' and st == 412 and pb.get('reason') == 'AUTHORIZATION_MISSING' and c['tokenIn'].lower() != NATIVE:
            info('dry mode: ERC20 funding precondition not met, prepare refused as documented', checks); rec['status'] = 'PASS'; return
        expect(st == 200, f'prepare {st} {pb.get("reason")} {pb.get("message", "")[:160]}', checks)
        p = pb['prepared']
        rec['prepared'] = {k: p.get(k) for k in ('prepareId', 'to', 'value', 'routeHash', 'executionVersion', 'engine', 'minNetOut',
                                                 'replayAmounts', 'preparedUntil', 'txDeadline', 'gasLimit', 'replay', 'calldata', 'fee')}
        expect(p['to'].lower() == ctx['router'], 'prepared.to = Router proxy', checks)
        expect(p['routeHash'] == q['routeHash'], 'prepared.routeHash = quote.routeHash', checks)
        expect(p['executionVersion'] == ctx['executionVersion'], 'prepared.executionVersion = on-chain', checks)
        expect(p['engine'].lower() == ctx['engine'], 'prepared.engine = on-chain engine()', checks)
        expect(p['value'] == (amount if c['tokenIn'].lower() == NATIVE else '0'), 'prepared.value matches input kind', checks)
        expect(p['calldata'][:10] == ctx['swapSelector'], 'calldata targets swap()', checks)
        expect(int(p['replayAmounts']['netOut']) >= int(p['minNetOut']), 'replay net >= bound floor', checks)
        if c.get('kind') == 'prepare-twice':
            st2, pb2 = api('POST', '/v1/prepare/swap', prep)
            expect(st2 == 200 and pb2['prepared']['prepareId'] != p['prepareId'], 'second prepare of the same quote succeeds with a new prepareId', checks)
            expect(pb2['prepared']['routeHash'] == p['routeHash'], 'both prepares embed the same route', checks)
        if mode == 'dry' or c.get('kind') == 'prepare-only':
            rec['status'] = 'PASS'; return

        if c.get('sleepBeforeSend'):
            time.sleep(c['sleepBeforeSend'])
        if c.get('kind') == 'send-revert':
            rec['sendError'] = expect_revert(ctx, p, ctx['deadlineSelector'], 'DeadlineExpired', checks)[-300:]
            rec['status'] = 'PASS'; return
        t0 = time.time()
        gas = p['gasLimit'] if p.get('gasLimit') not in (None, '0') else gas_with_headroom(sender, p, q.get('gasEstimate'))
        rec['gasLimit'] = gas
        rc = send(key, p['to'], p['calldata'], p['value'], gas)
        rec['tx'] = rc['transactionHash']; rec['block'] = int(rc['blockNumber'], 16); rec['gasUsed'] = int(rc['gasUsed'], 16)
        rec['sendSeconds'] = round(time.time() - t0, 1)
        if rc['status'] != '0x1':
            rec['revert'] = diagnose_revert(rc, p, sender)
        expect(rc['status'] == '0x1', f'swap mined status 1 {rec.get("revert", "")}', checks)
        s = decode_settled(rc, ctx['settledTopic'])
        rec['settled'] = s
        rec['hops'] = decode_hops(rc, ctx['hopTopic'])
        if any(l.get('jit') for l in q['legs']):
            info('Engine winners (instruction, candidate, adapter): '
                 f'{[(h["instruction"], h["candidate"], h["adapterId"]) for h in rec["hops"]]}', checks)
        expect(s['routeHash'] == p['routeHash'], 'SwapSettled.routeHash = prepared', checks)
        expect(s['executionVersion'] == p['executionVersion'], 'SwapSettled.executionVersion = prepared', checks)
        expect(s['feePolicyHash'] == p['fee']['policyHash'], 'SwapSettled.feePolicyHash = prepared', checks)
        expect(s['payer'] == sender.lower(), 'payer = sender', checks)
        expect(s['recipient'] == (c.get('recipient') or sender).lower(), 'recipient as prepared', checks)
        expect(s['amountIn'] == int(amount), 'amountIn exact', checks)
        expect(s['net'] >= int(p['minNetOut']), f'net {s["net"]} >= minNetOut {p["minNetOut"]}', checks)
        expect(s['gross'] == s['fee'] + s['net'], 'gross = fee + net', checks)
        expect(s['fee'] == s['gross'] * p['fee']['feeBps'] // 10000, 'fee = gross * feeBps / 10000', checks)
        quoted = int(q['amounts']['netOut'])
        rec['realizedVsQuotedBps'] = (quoted - s['net']) * 10000 // quoted if quoted else None
        info(f'realized net {s["net"]} vs quoted {quoted} ({rec["realizedVsQuotedBps"]} bps)', checks)
        results[c['name']] = s['net']

        proj = wait_projection(ctx, rc['transactionHash'], s['logIndex'], c.get('projectionTimeoutSec', 420))
        expect(proj is not None, 'projection appeared within timeout', checks)
        rec['projection'] = {k: proj.get(k) for k in ('blockNumber', 'routeHash', 'netAmountOut', 'grossAmountOut', 'feeAmount', 'routeKnown', 'txSender')}
        rec['projectionSeconds'] = round(time.time() - t0, 0)
        expect(proj['routeHash'] == s['routeHash'], 'projection.routeHash', checks)
        expect(int(proj['netAmountOut']) == s['net'] and int(proj['grossAmountOut']) == s['gross'] and int(proj['feeAmount']) == s['fee'], 'projection amounts = receipt', checks)
        expect(proj['payer'].lower() == s['payer'] and proj['recipient'].lower() == s['recipient'], 'projection payer/recipient', checks)
        expect(proj['tokenIn'].lower() == c['tokenIn'].lower() and proj['tokenOut'].lower() == c['tokenOut'].lower(), 'projection tokens as requested', checks)
        expect(int(proj['blockNumber']) == rec['block'] and proj['txSender'].lower() == sender.lower(), 'projection block and txSender', checks)
        expect(proj.get('routeKnown') is True, 'projection recovered route bytes', checks)
        rec['status'] = 'PASS'
    except Fail as e:
        rec['status'] = 'FAIL'; rec['error'] = str(e)
    except Exception as e:  # noqa: BLE001
        rec['status'] = 'ERROR'; rec['error'] = repr(e)
    finally:
        rec['checks'] = checks


# ---------------------------------------------------------------- routing shapes and concurrency


def api_swap_case(name, ctx, report, results, **fields):
    """Run one API-driven case nested under a scenario and return its report record."""
    c = {'name': name, 'tokenIn': NATIVE, 'tokenOut': ctx['symbols']['USDC'], 'amountIn': '1000000000000000', 'constraints': {'allowJit': False}}
    c.update(fields)
    run_case(c, ctx, report, results)
    return report[-1]


def jit_direct(c, ctx, report, results, rec, checks):
    """Encode a JIT_SWAP route by hand (baseline plus every other source that routes the pair alone) and send it straight
    to the Router. Covers the Engine's candidate selection, which the solver has not emitted so far, and shows how the
    API projects a settlement whose route bytes it never prepared."""
    amount = c['amountIn']
    best_symbol, cands = None, []
    for symbol in ('USDT', 'USDC'):
        if symbol not in ctx['symbols']:
            continue
        found = []
        for source, adapter_id in ctx['sources'].items():
            q = quote_single_leg(ctx, NATIVE, ctx['symbols'][symbol], amount, source)
            if not q:
                continue
            leg = q['legs'][0]
            found.append({'source': source, 'adapterId': adapter_id, 'payload': leg_payload(ctx, leg), 'quoted': int(leg['amountOut']), 'pool': leg['pool']})
        if len(found) > len(cands):
            best_symbol, cands = symbol, found
    expect(len(cands) >= 2, f'at least two sources route MNT -> {best_symbol} alone ({[x["source"] for x in cands]})', checks)
    cands.sort(key=lambda x: -x['quoted'])
    token_out = ctx['symbols'][best_symbol]
    # The baseline is the second-best source, so a correct selection shows up as candidateIndex > 0.
    ordered = [cands[1], cands[0]] + cands[2:]
    rec['tokenOut'] = best_symbol
    rec['candidates'] = ordered
    route = encode_jit_route(ctx['wrappedNative'], token_out, ordered)
    rec['route'] = route
    min_out = cands[0]['quoted'] * 90 // 100
    request = (f"({NATIVE},{token_out},{amount},{min_out},{ctx['sender']},{int(time.time()) + DEADLINE_SEC},"
               f"{ctx['feePolicyHash']},{ctx['executionVersion']})")
    calldata = cast('calldata', SWAP_SIG, request, route)
    prepared = {'to': ctx['router'], 'calldata': calldata, 'value': amount}
    reverted, msg = estimate_reverts(ctx, prepared)
    expect(not reverted, f'hand-built JIT route passes estimateGas ({msg[-160:]})', checks)
    if ctx['mode'] == 'dry':
        return
    t0 = time.time()
    rc = send(ctx['key'], ctx['router'], calldata, amount, gas_with_headroom(ctx['sender'], prepared))
    rec['tx'] = rc['transactionHash']; rec['block'] = int(rc['blockNumber'], 16); rec['gasUsed'] = int(rc['gasUsed'], 16)
    expect(rc['status'] == '0x1', 'JIT swap mined status 1', checks)
    s = decode_settled(rc, ctx['settledTopic']); rec['settled'] = s
    hops = decode_hops(rc, ctx['hopTopic']); rec['hops'] = hops
    expect(len(hops) == 1, f'one HopExecuted ({len(hops)})', checks)
    hop = hops[0]
    winner = ordered[hop['candidate']] if hop['candidate'] < len(ordered) else None
    expect(winner is not None and winner['adapterId'] == hop['adapterId'], 'HopExecuted.adapterId = chosen candidate', checks)
    expect(hop['amountIn'] == int(amount) and hop['amountOut'] == s['gross'], 'hop amounts = exact input and gross output', checks)
    expect(s['net'] >= min_out and s['gross'] == s['fee'] + s['net'], 'floor honoured, gross = fee + net', checks)
    # The Engine re-quotes every candidate at execution; the snapshot winner is the expectation, not a guarantee.
    warn(winner['source'] == cands[0]['source'], f'Engine chose {winner["source"]} (candidate {hop["candidate"]}); best quoted was {cands[0]["source"]}', checks)
    info(f'JIT output vs baseline quote: {(hop["amountOut"] - ordered[0]["quoted"]) * 10000 // ordered[0]["quoted"]} bps', checks)
    results[c['name']] = s['net']
    proj = wait_projection(ctx, rc['transactionHash'], s['logIndex'])
    expect(proj is not None, 'projection appeared for a settlement the API did not prepare', checks)
    rec['projection'] = {k: proj.get(k) for k in ('blockNumber', 'routeHash', 'netAmountOut', 'routeKnown', 'txSender')}
    rec['projectionSeconds'] = round(time.time() - t0, 0)
    expect(int(proj['netAmountOut']) == s['net'] and proj['routeHash'] == s['routeHash'], 'projection amounts and routeHash', checks)
    info(f'projection.routeKnown = {proj.get("routeKnown")} for route bytes the API never prepared', checks)


def concurrent_sends(c, ctx, report, results, rec, checks):
    """Three prepared swaps broadcast back to back with consecutive nonces: all must settle and all must be projected."""
    if ctx['mode'] == 'dry':
        rec['status'] = 'SKIP'; rec['note'] = 'full mode only'; return
    preps = []
    for amount in c['amounts']:
        st, qb = api('POST', '/v1/quote', {'intent': {'chainId': ctx['chainId'], 'tokenIn': c['tokenIn'], 'tokenOut': c['tokenOut'],
                                                      'amountIn': amount, 'constraints': {'allowJit': False}}})
        expect(st == 200, f'quote {amount}: {st} {qb.get("reason")}', checks)
        deadline = (datetime.now(timezone.utc) + timedelta(seconds=DEADLINE_SEC)).isoformat().replace('+00:00', 'Z')
        st, pb = api('POST', '/v1/prepare/swap', {'quoteId': qb['quote']['quoteId'], 'from': ctx['sender'], 'slippageBps': 100, 'deadline': deadline})
        expect(st == 200, f'prepare {amount}: {st} {pb.get("reason")}', checks)
        preps.append(pb['prepared'])
    nonce = int(cast('nonce', '--rpc-url', RPC, ctx['sender']))
    hashes = []
    for i, p in enumerate(preps):
        gas = gas_with_headroom(ctx['sender'], p)
        out = cast('send', '--rpc-url', RPC, '--private-key', ctx['key'], '--async', '--nonce', str(nonce + i), '--value', p['value'],
                   '--gas-limit', gas, p['to'], p['calldata'], timeout=120)
        hashes.append(out.split()[-1])
    rec['txs'] = hashes
    settled = []
    for h in hashes:
        rc = wait_receipt(h)
        expect(rc['status'] == '0x1', f'{h[:12]} mined status 1', checks)
        settled.append((rc, decode_settled(rc, ctx['settledTopic'])))
    info(f'blocks {[int(rc["blockNumber"], 16) for rc, _ in settled]}', checks)
    for (rc, s), p in zip(settled, preps):
        expect(s['routeHash'] == p['routeHash'] and s['net'] >= int(p['minNetOut']), f'{rc["transactionHash"][:12]} settled as prepared', checks)
    for rc, s in settled:
        proj = wait_projection(ctx, rc['transactionHash'], s['logIndex'])
        expect(proj is not None and int(proj['netAmountOut']) == s['net'], f'{rc["transactionHash"][:12]} projected with the settled net', checks)
    results[c['name']] = settled[0][1]['net']


# ---------------------------------------------------------------- catalog consistency


def sources_vs_registry(c, ctx, report, results, rec, checks):
    """/v1/sources must describe the AdapterRegistry: ids, enabled flags, executor and quoter code."""
    st, b = api('GET', f'/v1/sources?chainId={ctx["chainId"]}')
    expect(st == 200, f'/v1/sources {st}', checks)
    count = int(call(ctx['registry'], 'adapterCount()(uint256)'))
    rec['adapterCount'] = count
    served = {s['adapterId']: s for s in b['sources']}
    for adapter_id in range(1, count + 1):
        e = adapter_entry(ctx, adapter_id, fresh=True)
        s = served.get(adapter_id)
        if s is None:
            warn(not e['enabled'], f'adapter {adapter_id} enabled on-chain but absent from /v1/sources', checks)
            continue
        expect(e['enabled'] == (s['state'] == 'active'), f'adapter {adapter_id} ({s["key"]}): registry enabled={e["enabled"]}, API state={s["state"]}', checks)
        for role in ('executor', 'quoter'):
            if s.get(role):
                expect(s[role].lower() == e[role], f'adapter {adapter_id}: /v1/sources {role} = registry', checks)
        if e['enabled']:
            code = cast('code', '--rpc-url', RPC, e['executor'])
            expect(len(code) > 4, f'adapter {adapter_id}: executor has code', checks)
    unknown = [i for i in served if i < 1 or i > count]
    expect(not unknown, f'/v1/sources ids within adapterCount ({unknown})', checks)
    rec['sources'] = {s['key']: (s['adapterId'], s['state']) for s in b['sources']}


def tokens_vs_chain(c, ctx, report, results, rec, checks):
    """/v1/tokens decimals (and symbols, softly) must match the token contracts."""
    st, b = api('GET', f'/v1/tokens?chainId={ctx["chainId"]}')
    expect(st == 200, f'/v1/tokens {st}', checks)
    tokens = [t for t in b['tokens'] if t['address'].lower() != NATIVE][:40]
    for t in tokens:
        dec = int(call(t['address'], 'decimals()(uint8)'))
        expect(dec == int(t['decimals']), f'{t["symbol"]} decimals {t["decimals"]} = on-chain {dec}', checks)
        try:
            sym = call(t['address'], 'symbol()(string)').strip().strip('"')
            warn(sym.lower() == t['symbol'].lower(), f'{t["symbol"]}: on-chain symbol {sym}', checks)
        except Fail:
            info(f'{t["symbol"]}: symbol() not readable as string', checks)
    rec['tokens'] = len(tokens)


def system_info(c, ctx, report, results, rec, checks):
    st, b = api('GET', '/v1/system/info')
    expect(st == 200, f'/v1/system/info {st}', checks)
    rec['info'] = b
    expect(str(b.get('chainId')) == ctx['chainId'], 'chainId', checks)
    for key, want in (('router', ctx['router']), ('engine', ctx['engine']), ('registry', ctx['registry']), ('executionVersion', ctx['executionVersion'])):
        if key in b:
            expect(str(b[key]).lower() == want, f'{key} = on-chain', checks)
    if 'paused' in b:
        expect(str(b['paused']).lower() == ctx['paused'], 'paused flag = Router', checks)
    info(f'fields: {sorted(b)}', checks)


def projection_pagination(c, ctx, report, results, rec, checks):
    st, b = api('GET', f'/v1/swaps?chainId={ctx["chainId"]}&payer={ctx["sender"]}&pageSize=2')
    expect(st == 200 and len(b.get('swaps', [])) <= 2, f'/v1/swaps pageSize=2 honoured ({st}, {len(b.get("swaps", []))})', checks)
    key = next((k for k in ('nextPageToken', 'nextCursor', 'cursor', 'next') if b.get(k)), None)
    rec['pageKeys'] = sorted(b)
    if key:
        first = [s['txHash'] for s in b.get('swaps', [])]
        tried = {}
        for param in ('pageToken', 'cursor', 'nextPageToken', 'token'):
            st2, b2 = api('GET', f'/v1/swaps?chainId={ctx["chainId"]}&payer={ctx["sender"]}&pageSize=2&{param}={b[key]}')
            second = [s['txHash'] for s in b2.get('swaps', [])]
            tried[param] = (st2, second)
            if st2 == 200 and second and not set(first) & set(second):
                break
        rec['pages'] = {'first': first, 'tried': tried}
        expect(any(st2 == 200 and sec and not set(first) & set(sec) for st2, sec in tried.values()),
               f'second page is disjoint from the first (response key {key}; tried {list(tried)})', checks)
    else:
        info('no cursor field in the list response', checks)
    st, b = api('GET', f'/v1/swaps?chainId={ctx["chainId"]}&payer={ctx["sender"]}&finalizedOnly=true&pageSize=5')
    warn(st == 200, f'finalizedOnly list {st}', checks)


# ---------------------------------------------------------------- governance scenarios (live state changes, restored)


def safe_exec(ctx, safe, target, data, what, checks):
    """Safe.execTransaction from the sole owner with a pre-validated signature (r = owner, s = 0, v = 1)."""
    sig = '0x' + ctx['sender'][2:].lower().rjust(64, '0') + '0' * 64 + '01'
    calldata = cast('calldata', SAFE_EXEC_SIG, target, '0', data, '0', '0', '0', '0', ZERO_ADDRESS, ZERO_ADDRESS, sig)
    rc = send(ctx['key'], safe, calldata)
    expect(rc['status'] == '0x1', f'{what}: Safe transaction mined', checks)
    expect(not any(l['topics'][0].lower() == ctx['safeFailureTopic'] for l in rc['logs']), f'{what}: inner call succeeded', checks)
    return rc['transactionHash']


def timelock_batch(ctx, calls, what, checks):
    """Schedule a batch through the governance Safe, wait for the Timelock delay, execute it. calls = [(target, calldata)]."""
    targets = '[' + ','.join(t for t, _ in calls) + ']'
    values = '[' + ','.join('0' for _ in calls) + ']'
    payloads = '[' + ','.join(d for _, d in calls) + ']'
    salt = '0x' + os.urandom(32).hex()
    op = call(ctx['timelock'], 'hashOperationBatch(address[],uint256[],bytes[],bytes32,bytes32)(bytes32)', targets, values, payloads, ZERO_WORD, salt)
    delay = int(call(ctx['timelock'], 'getMinDelay()(uint256)'))
    schedule = cast('calldata', 'scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)', targets, values, payloads, ZERO_WORD, salt, str(delay))
    t0 = time.time()
    txs = [safe_exec(ctx, ctx['governanceSafe'], ctx['timelock'], schedule, f'{what}: schedule', checks)]
    expect(call(ctx['timelock'], 'isOperationPending(bytes32)(bool)', op) == 'true', f'{what}: operation pending', checks)
    while call(ctx['timelock'], 'isOperationReady(bytes32)(bool)', op) != 'true':
        if time.time() - t0 > delay + 300:
            expect(False, f'{what}: operation ready within delay {delay}s', checks)
        time.sleep(5)
    expect(True, f'{what}: operation ready after the delay', checks)
    execute = cast('calldata', 'executeBatch(address[],uint256[],bytes[],bytes32,bytes32)', targets, values, payloads, ZERO_WORD, salt)
    txs.append(safe_exec(ctx, ctx['governanceSafe'], ctx['timelock'], execute, f'{what}: execute', checks))
    expect(call(ctx['timelock'], 'isOperationDone(bytes32)(bool)', op) == 'true', f'{what}: operation done', checks)
    info(f'{what}: through the Timelock in {time.time() - t0:.0f}s (delay {delay}s)', checks)
    return txs


def governance_guard(ctx, rec, checks):
    """Governance scenarios run only in full mode with the signer as sole owner of both Safes; otherwise SKIP."""
    if ctx['mode'] != 'full':
        rec['status'] = 'SKIP'; rec['note'] = 'full mode only'; return False
    for name in ('governanceSafe', 'operatorSafe'):
        if not ctx.get(name):
            rec['status'] = 'SKIP'; rec['note'] = f'{name} unknown (profile or LIVE_E2E_* env)'; return False
        owners = call(ctx[name], 'getOwners()(address[])').lower()
        threshold = int(call(ctx[name], 'getThreshold()(uint256)'))
        if ctx['sender'].lower() not in owners or threshold != 1:
            rec['status'] = 'SKIP'; rec['note'] = f'{name} is not a 1/1 Safe owned by the signer'; return False
    for role in ('PROPOSER_ROLE', 'EXECUTOR_ROLE'):
        expect(call(ctx['timelock'], 'hasRole(bytes32,address)(bool)', cast('keccak', role), ctx['governanceSafe']) == 'true',
               f'governance Safe holds {role} on the Timelock', checks)
    lag = wait_for_api(lambda: (lambda r: r[0] == 200 and r[1]['quote']['fee']['policyHash'] == ctx['feePolicyHash'])(
        quote_and_prepare(ctx, ctx['symbols']['USDC'])[:2]), 180)
    expect(lag is not None, 'API quotes under the current on-chain policy before the scenario', checks)
    return True


def quote_and_prepare(ctx, token_out, constraints=None, quote_id=None):
    """One quote + prepare without assertions; returns (quoteStatus, quoteBody, prepareStatus, prepareBody)."""
    st, qb = api('POST', '/v1/quote', {'intent': {'chainId': ctx['chainId'], 'tokenIn': NATIVE, 'tokenOut': token_out, 'amountIn': '1000000000000000',
                                                  'constraints': constraints or {'allowJit': False}}})
    if st != 200 and not quote_id:
        return st, qb, None, None
    deadline = (datetime.now(timezone.utc) + timedelta(seconds=DEADLINE_SEC)).isoformat().replace('+00:00', 'Z')
    st2, pb = api('POST', '/v1/prepare/swap', {'quoteId': quote_id or qb['quote']['quoteId'], 'from': ctx['sender'], 'slippageBps': 100, 'deadline': deadline})
    return st, qb, st2, pb


def wait_for_api(predicate, timeout, step=10):
    """Poll a predicate until true; returns the seconds it took or None."""
    t0 = time.time()
    while time.time() - t0 < timeout:
        if predicate():
            return round(time.time() - t0)
        time.sleep(step)
    return None


def status_shows_paused(ctx, paused):
    """GET /v1/status agrees with the Router's paused flag: paused means no swap can be prepared."""
    st, s = api('GET', f'/v1/status?chain_id={ctx["chainId"]}')
    return st == 200 and s.get('paused') is paused and s.get('swapAvailable') is (not paused)


def governance_pause(c, ctx, report, results, rec, checks):
    """Pause through the Timelock, unpause through the operator Safe. The API must never hand out an executable
    transaction while paused, and a transaction prepared before the pause must be refused by the node."""
    if not governance_guard(ctx, rec, checks):
        return
    router = ctx['router']
    expect(call(router, 'paused()(bool)') == 'false', 'Router not paused before the scenario', checks)
    before = api_swap_case(f'{c["name"]}/prepare-before-pause', ctx, report, results, kind='prepare-only')
    expect(before['status'] == 'PASS', 'a transaction was prepared before the pause', checks)
    rec['pauseTxs'] = timelock_batch(ctx, [(router, cast('calldata', 'setPaused(bool)', 'true'))], 'pause', checks)
    try:
        expect(call(router, 'paused()(bool)') == 'true', 'Router paused on-chain', checks)
        expect_revert(ctx, before['prepared'], ctx['entryPausedSelector'], 'pre-pause transaction while paused', checks)
        outcome = {}

        def refused():
            st, qb, st2, pb = quote_and_prepare(ctx, ctx['symbols']['USDC'])
            outcome.update({'quote': (st, qb.get('reason')), 'prepare': (st2, (pb or {}).get('reason'))})
            if st2 == 200:
                reverted, _ = estimate_reverts(ctx, pb['prepared'])
                expect(reverted, 'a transaction prepared during the pause is refused by the node', checks)
            return st != 200 or st2 != 200
        lag = wait_for_api(refused, 120)
        rec['pausedOutcome'] = outcome
        warn(lag is not None, f'API refuses quote/prepare while paused (after {lag}s): {outcome}', checks)
        lag = wait_for_api(lambda: status_shows_paused(ctx, True), 120, step=2)
        rec['statusPausedSeconds'] = lag
        warn(lag is not None, f'/v1/status reports paused and swapAvailable=false (within {lag}s of the checks above)', checks)
    finally:
        rec['unpauseTx'] = safe_exec(ctx, ctx['operatorSafe'], router, cast('calldata', 'setPaused(bool)', 'false'), 'unpause via operator Safe', checks)
    expect(call(router, 'paused()(bool)') == 'false', 'Router unpaused on-chain', checks)
    lag = wait_for_api(lambda: status_shows_paused(ctx, False), 180, step=2)
    rec['statusResumedSeconds'] = lag
    warn(lag is not None, f'/v1/status reports unpaused and swapAvailable=true (after {lag}s)', checks)
    lag = wait_for_api(lambda: quote_and_prepare(ctx, ctx['symbols']['USDC'])[2] == 200, 180)
    warn(lag is not None, f'API prepares again after the unpause (after {lag}s)', checks)
    if lag is not None:
        after = api_swap_case(f'{c["name"]}/swap-after-unpause', ctx, report, results)
        expect(after['status'] == 'PASS', 'swap after the unpause settled and projected', checks)


def governance_fee(c, ctx, report, results, rec, checks):
    """Switch SPOT to a 5 bps policy with the same recipient, swap under it, restore the zero-fee policy."""
    if not governance_guard(ctx, rec, checks):
        return
    router, old = ctx['router'], ctx['feePolicyHash']
    terms = f'(1,5,{ctx["feeRecipient"]})'
    new = call(router, 'hashFeePolicy((uint8,uint16,address))(bytes32)', terms)
    rec['policies'] = {'old': old, 'new': new}
    try:  # a previous run leaves the policy registered but disabled; a fresh deployment has never seen it
        call(router, 'getFeePolicy(bytes32)((uint8,uint16,address),bool)', new)
        calls = [(router, cast('calldata', 'setFeePolicyEnabled(bytes32,bool)', new, 'true'))]
    except Fail:
        calls = [(router, cast('calldata', 'registerFeePolicy((uint8,uint16,address))', terms))]
    calls.append((router, cast('calldata', 'setCurrentFeePolicy(uint8,bytes32)', '1', new)))
    before = api_swap_case(f'{c["name"]}/prepare-before-switch', ctx, report, results, kind='prepare-only')
    expect(before['status'] == 'PASS', 'a transaction was prepared under the old policy', checks)
    rec['switchTxs'] = timelock_batch(ctx, calls, 'fee switch', checks)
    try:
        expect(call(router, 'currentFeePolicy(uint8)(bytes32)', 1) == new, 'SPOT policy = 5 bps policy on-chain', checks)
        ctx['feePolicyHash'] = new
        expect_revert(ctx, before['prepared'], ctx['feeMismatchSelector'], 'pre-switch transaction', checks)
        st, qb, st2, pb = quote_and_prepare(ctx, ctx['symbols']['USDC'], quote_id=before['quote']['quoteId'])
        if st2 == 200:
            expect_revert(ctx, pb['prepared'], ctx['feeMismatchSelector'], 'prepare of the pre-switch quote', checks)
            warn(False, 'API re-prepared a quote whose fee policy changed instead of refusing it', checks)
        else:
            warn(pb.get('reason') in ('DEPENDENCY_CHANGED', 'REQUOTE_REQUIRED', 'REPLAY_REVERTED', 'QUOTE_NOT_FOUND'),
                 f'pre-switch quote refused: {st2} {pb.get("reason")}', checks)
        lag = wait_for_api(lambda: (lambda r: r[0] == 200 and r[1]['quote']['fee']['policyHash'] == new)(quote_and_prepare(ctx, ctx['symbols']['USDC'])[:2]), 180)
        rec['apiPolicyLagSeconds'] = lag
        warn(lag is not None, f'API quotes under the new policy (after {lag}s)', checks)
        if lag is not None:
            token_out = ctx['symbols']['USDC']
            bal0 = int(call(token_out, 'balanceOf(address)(uint256)', ctx['feeRecipient']).split()[0])
            swap = api_swap_case(f'{c["name"]}/swap-at-5bps', ctx, report, results, amountIn='200000000000000000')  # 0.2 MNT, so 5 bps > 0
            expect(swap['status'] == 'PASS', 'swap under the 5 bps policy settled and projected', checks)
            s = swap['settled']
            expect(s['feePolicyHash'] == new and s['feeToken'] == token_out.lower(), 'settled under the new policy, fee in tokenOut', checks)
            expect(s['fee'] > 0 and s['fee'] == s['gross'] * 5 // 10000, f'fee {s["fee"]} = 5 bps of gross {s["gross"]}', checks)
            bal1 = int(call(token_out, 'balanceOf(address)(uint256)', ctx['feeRecipient']).split()[0])
            expect(bal1 - bal0 == s['fee'], f'fee recipient balance grew by the fee ({bal1 - bal0})', checks)
            expect(int(swap['projection']['feeAmount']) == s['fee'], 'projection carries the fee', checks)
    finally:
        ctx['feePolicyHash'] = old
        rec['restoreTxs'] = timelock_batch(ctx, [(router, cast('calldata', 'setCurrentFeePolicy(uint8,bytes32)', '1', old)),
                                                 (router, cast('calldata', 'setFeePolicyEnabled(bytes32,bool)', new, 'false'))], 'fee restore', checks)
        lag = wait_for_api(lambda: (lambda r: r[0] == 200 and r[1]['quote']['fee']['policyHash'] == old)(quote_and_prepare(ctx, ctx['symbols']['USDC'])[:2]), 180)
        warn(lag is not None, f'API quotes under the restored policy (after {lag}s)', checks)
    expect(call(router, 'currentFeePolicy(uint8)(bytes32)', 1) == old, 'SPOT policy restored on-chain', checks)


def governance_adapter(c, ctx, report, results, rec, checks):
    """Disable one adapter through the Timelock: routes through it must be refused on-chain and dropped by the API;
    re-enable it and swap through it again."""
    if not governance_guard(ctx, rec, checks):
        return
    source = next((s for s in ('agni-v3', 'fusionx-v3', 'oku-v3', 'fluxion-v3') if s in ctx['pairs']), None) or next(iter(ctx['pairs']), None)
    if not source:
        rec['status'] = 'SKIP'; rec['note'] = 'no source with a routable pair'; return
    adapter_id, token_out = ctx['sources'][source], ctx['symbols'][ctx['pairs'][source]]
    only = {'allowJit': False, 'excludedSources': [s for s in ctx['sources'] if s != source]}
    rec['adapter'] = {'source': source, 'adapterId': adapter_id}
    before = api_swap_case(f'{c["name"]}/prepare-before-disable', ctx, report, results, kind='prepare-only', tokenOut=token_out,
                           constraints=only, expectSources=[source])
    expect(before['status'] == 'PASS', f'a transaction through {source} was prepared before the disable', checks)
    registry = ctx['registry']
    rec['disableTxs'] = timelock_batch(ctx, [(registry, cast('calldata', 'disableAdapter(uint16)', str(adapter_id)))], f'disable adapter {adapter_id}', checks)
    try:
        expect(not adapter_entry(ctx, adapter_id, fresh=True)['enabled'], 'adapter disabled on-chain', checks)
        expect_revert(ctx, before['prepared'], ctx['invalidAdapterSelector'], 'route through the disabled adapter', checks)

        def dropped():
            st, b = api('GET', f'/v1/sources?chainId={ctx["chainId"]}')
            state = next((s['state'] for s in b.get('sources', []) if s['key'] == source), None)
            rec['stateWhileDisabled'] = state
            return state not in (None, 'active')
        lag = wait_for_api(dropped, 180)
        warn(lag is not None, f'/v1/sources shows {source} as {rec.get("stateWhileDisabled")} (after {lag}s)', checks)
        st, qb, st2, pb = quote_and_prepare(ctx, token_out, only)
        if st2 == 200:
            expect_revert(ctx, pb['prepared'], ctx['invalidAdapterSelector'], 'prepare through the disabled adapter', checks)
            warn(False, 'API still prepares through the disabled adapter', checks)
        else:
            warn(st == 422 and qb.get('reason') == 'NO_ROUTE', f'quote through the disabled source alone: {st} {qb.get("reason")}', checks)
        st, qb, st2, pb = quote_and_prepare(ctx, ctx['symbols']['USDC'])
        expect(st == 200, f'best route still available from the other sources ({st} {qb.get("reason")})', checks)
        used = {l['source'] for l in qb['quote']['legs']}
        if source in used:
            warn(False, f'best route still uses {source}', checks)
            if st2 == 200:
                expect_revert(ctx, pb['prepared'], ctx['invalidAdapterSelector'], 'best route through the disabled adapter', checks)
        else:
            info(f'best route now uses {sorted(used)}', checks)
    finally:
        rec['enableTxs'] = timelock_batch(ctx, [(registry, cast('calldata', 'enableAdapter(uint16)', str(adapter_id)))], f'enable adapter {adapter_id}', checks)
    expect(adapter_entry(ctx, adapter_id, fresh=True)['enabled'], 'adapter enabled again on-chain', checks)
    lag = wait_for_api(lambda: quote_and_prepare(ctx, token_out, only)[2] == 200, 180)
    warn(lag is not None, f'API routes through {source} again (after {lag}s)', checks)
    if lag is not None:
        after = api_swap_case(f'{c["name"]}/swap-after-enable', ctx, report, results, tokenOut=token_out, constraints=only, expectSources=[source])
        expect(after['status'] == 'PASS', f'swap through {source} after the re-enable settled and projected', checks)


def quote_get(c, ctx, report, results, rec, checks):
    """GET /v1/quote with the intent in the URL must match POST and every public response must be Cache-Control: no-store."""
    st, pb = api('POST', '/v1/quote', {'intent': {'chainId': ctx['chainId'], 'tokenIn': c['tokenIn'], 'tokenOut': c['tokenOut'], 'amountIn': c['amountIn'],
                                                  'constraints': {'allowJit': False}}})
    expect(st == 200, f'POST quote {st}', checks)
    expect('no-store' in LAST_HEADERS.get('cache-control', ''), f'POST quote Cache-Control: {LAST_HEADERS.get("cache-control")}', checks)
    intent = {'chainId': ctx['chainId'], 'tokenIn': c['tokenIn'], 'tokenOut': c['tokenOut'], 'amountIn': c['amountIn'], 'constraints': {'allowJit': False}}
    forms = {
        'dotted': '&'.join(f'intent.{k}={v}' for k, v in intent.items() if k != 'constraints') + '&intent.constraints.allowJit=false',
        'json': 'intent=' + urllib.parse.quote(json.dumps(intent, separators=(',', ':'))),
        'bracket': '&'.join(f'intent[{k}]={v}' for k, v in intent.items() if k != 'constraints') + '&intent[constraints][allowJit]=false',
        'flat': '&'.join(f'{k}={v}' for k, v in intent.items() if k != 'constraints') + '&allowJit=false',
    }
    tried = {}
    for form, query in forms.items():
        st, gb = api('GET', '/v1/quote?' + query)
        tried[form] = (st, gb.get('reason'), gb.get('message', '')[:100])
        if st == 200:
            break
    rec['getForms'] = tried
    expect(st == 200, f'GET quote accepted one of {list(forms)}: {tried}', checks)
    info(f'GET quote form accepted: {form}', checks)
    expect('no-store' in LAST_HEADERS.get('cache-control', ''), f'GET quote Cache-Control: {LAST_HEADERS.get("cache-control")}', checks)
    p, g = pb['quote'], gb['quote']
    expect(g['quoteId'] != p['quoteId'], 'GET issues its own quoteId', checks)
    expect(g['routeHash'] == p['routeHash'] and g['fee']['policyHash'] == p['fee']['policyHash'], 'GET route and fee policy = POST', checks)
    net_p, net_g = int(p['amounts']['netOut']), int(g['amounts']['netOut'])
    warn(abs(net_p - net_g) * 10000 <= max(net_p, 1), f'GET net {net_g} within 1 bps of POST net {net_p}', checks)
    for path in ('/v1/sources?chainId=' + ctx['chainId'], '/v1/tokens?chainId=' + ctx['chainId'], '/v1/system/info'):
        api('GET', path)
        expect('no-store' in LAST_HEADERS.get('cache-control', ''), f'{path.split("?")[0]} Cache-Control: {LAST_HEADERS.get("cache-control")}', checks)


def restore_state(ctx):
    """Bring an interrupted governance run back: unpause, zero-fee SPOT policy, every API-active adapter enabled."""
    checks, router, registry = [], ctx['router'], ctx['registry']
    if call(router, 'paused()(bool)') == 'true':
        safe_exec(ctx, ctx['operatorSafe'], router, cast('calldata', 'setPaused(bool)', 'false'), 'unpause', checks)
    calls = []
    current = call(router, 'currentFeePolicy(uint8)(bytes32)', 1)
    terms = call(router, 'getFeePolicy(bytes32)((uint8,uint16,address),bool)', current)
    fee_bps = int([f for f in re.split(r'[\s,()]+', terms) if f][1])
    if fee_bps != 0:
        zero = call(router, 'hashFeePolicy((uint8,uint16,address))(bytes32)', f'(1,0,{ctx["feeRecipient"]})')
        calls += [(router, cast('calldata', 'setCurrentFeePolicy(uint8,bytes32)', '1', zero)),
                  (router, cast('calldata', 'setFeePolicyEnabled(bytes32,bool)', current, 'false'))]
        print(f'SPOT policy is {fee_bps} bps ({current}); restoring {zero}')
    # Every source the API serves in any state (a disabled one is listed as 'excluded', so ctx['sources'] would miss it);
    # adapters the API does not list at all (retired ids) are left alone.
    served = api('GET', f'/v1/sources?chainId={ctx["chainId"]}')[1]['sources']
    for s_ in served:
        if not adapter_entry(ctx, s_['adapterId'], fresh=True)['enabled']:
            calls.append((registry, cast('calldata', 'enableAdapter(uint16)', str(s_['adapterId']))))
            print(f'adapter {s_["adapterId"]} ({s_["key"]}, API state {s_["state"]}) is disabled on-chain; re-enabling')
    if calls:
        timelock_batch(ctx, calls, 'restore', checks)
    for st, msg in checks:
        print(' ', st, msg)
    print('paused', call(router, 'paused()(bool)'), 'SPOT', call(router, 'currentFeePolicy(uint8)(bytes32)', 1),
          'adapters', {s_['adapterId']: adapter_entry(ctx, s_['adapterId'], fresh=True)['enabled'] for s_ in served})


SPECIAL_KINDS = {
    'quote-get': quote_get, 'jit-direct': jit_direct, 'concurrent': concurrent_sends, 'sources-vs-registry': sources_vs_registry,
    'tokens-vs-chain': tokens_vs_chain, 'system-info': system_info, 'projection-pagination': projection_pagination,
    'governance-pause': governance_pause, 'governance-fee': governance_fee, 'governance-adapter': governance_adapter,
}


def ensure_allowance(ctx, token, amount, checks):
    sender, key = ctx['sender'], ctx['key']
    st, b = api('GET', f'/v1/approve/allowance?chainId={ctx["chainId"]}&token={token}&owner={sender}')
    expect(st == 200, f'allowance query {st}', checks)
    if int(b['allowance']) >= int(amount):
        return None
    st, tx = api('GET', f'/v1/approve/transaction?chainId={ctx["chainId"]}&token={token}&amount={amount}')
    expect(st == 200, f'approve transaction {st}', checks)
    rc = send(key, tx['to'], tx['data'])
    expect(rc['status'] == '0x1', 'approve mined', checks)
    # The API reads allowances at its own anchor block, which lags the chain head; a prepare issued before it
    # catches up is refused with AUTHORIZATION_MISSING. Wait for visibility and record the lag.
    t0 = time.time()
    while time.time() - t0 < 180:
        st, b = api('GET', f'/v1/approve/allowance?chainId={ctx["chainId"]}&token={token}&owner={sender}')
        if st == 200 and int(b['allowance']) >= int(amount):
            break
        time.sleep(3)
    info(f'approve mined in block {int(rc["blockNumber"], 16)}; API saw the allowance after {time.time() - t0:.0f}s', checks)
    return rc['transactionHash']


# ---------------------------------------------------------------- main


def build_context(mode, governance=()):
    sender, key = load_signer(mode)
    envs = load_profile().get('envs', {})
    chain_id = str(int(cast('chain-id', '--rpc-url', RPC)))
    st, info_ = api('GET', '/v1/system/info')
    if st != 200 or info_.get('chainId') != chain_id:
        raise Fail(f'API serves chain {info_.get("chainId")} but RPC is chain {chain_id}')
    router = api('GET', f'/v1/approve/spender?chainId={chain_id}')[1]['address'].lower()
    sources = api('GET', f'/v1/sources?chainId={chain_id}')[1]['sources']
    tokens = api('GET', f'/v1/tokens?chainId={chain_id}')[1]['tokens']
    ctx = {
        'mode': mode, 'sender': sender, 'key': key, 'chainId': chain_id, 'router': router,
        'registry': call(router, 'registry()(address)').lower(),
        'engine': call(router, 'engine()(address)').lower(),
        'executionVersion': call(router, 'executionVersion()(bytes32)'),
        'feePolicyHash': call(router, 'currentFeePolicy(uint8)(bytes32)', 1),
        'paused': call(router, 'paused()(bool)'),
        'apiVersion': info_.get('version'),
        'sources': {s['key']: s['adapterId'] for s in sources if s['state'] == 'active'},
        'models': {s['key']: s['model'] for s in sources},
        'symbols': {t['symbol']: t['address'] for t in tokens},
        'adapters': {},
        'settledTopic': cast('keccak', SWAP_SETTLED_SIG).lower(),
        'swapSelector': cast('sig', 'swap((address,address,uint256,uint256,address,uint256,bytes32,bytes32),bytes)')[:10].lower(),
        'deadlineSelector': cast('sig', 'DeadlineExpired()')[:10].lower(),
        'altRecipient': call(router, 'guardian()(address)').lower(),
        'wrappedNative': call(router, 'wrappedNative()(address)').lower(),
        'hopTopic': cast('keccak', HOP_EXECUTED_SIG).lower(),
        'governance': list(governance),
    }
    ctx['pairs'] = discover_pairs(ctx)
    ctx['erc20Pairs'] = discover_erc20_pairs(ctx)
    if governance:
        policy = call(router, 'getFeePolicy(bytes32)((uint8,uint16,address),bool)', ctx['feePolicyHash'])
        ctx.update({
            'timelock': call(router, 'governance()(address)').lower(),
            'governanceSafe': (os.environ.get('LIVE_E2E_GOVERNANCE_SAFE') or envs.get('GOVERNANCE_MULTISIG') or '').lower() or None,
            'operatorSafe': call(router, 'operator()(address)').lower(),
            'feeRecipient': re.findall(r'0x[0-9a-fA-F]{40}', policy)[0].lower(),
            'safeFailureTopic': cast('keccak', 'ExecutionFailure(bytes32,uint256)').lower(),
            'entryPausedSelector': cast('sig', 'EntryPaused()')[:10].lower(),
            'feeMismatchSelector': cast('sig', 'FeePolicyMismatch()')[:10].lower(),
            'invalidAdapterSelector': cast('sig', 'InvalidAdapter(uint16)')[:10].lower(),
        })
    return ctx


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--mode', choices=['full', 'dry'], default='dry')
    ap.add_argument('--cases', help='JSON list of extra cases; a case with an existing name replaces it')
    ap.add_argument('--only', action='append', default=[])
    ap.add_argument('--governance', action='append', default=[], choices=[*GOVERNANCE_SCENARIOS, 'all'],
                    help='full mode only: change live Router/Registry state through the Timelock and restore it')
    ap.add_argument('--restore', action='store_true', help='undo an interrupted governance run (unpause, zero fee, enable adapters) and exit')
    ap.add_argument('--out', default=None)
    a = ap.parse_args()
    governance = list(GOVERNANCE_SCENARIOS) if 'all' in a.governance else [g for g in GOVERNANCE_SCENARIOS if g in a.governance]
    if (governance or a.restore) and a.mode != 'full':
        ap.error('--governance and --restore need --mode full')
    ctx = build_context(a.mode, governance or (['adapter'] if a.restore else []))
    if a.restore:
        restore_state(ctx)
        return
    cases = build_matrix(ctx, a.mode)
    if a.cases:
        extra = json.load(open(a.cases))
        by_name = {c['name']: c for c in cases}
        for c in extra:
            by_name[c['name']] = c
        cases = list(by_name.values())
    if a.only:
        missing = sorted(set(a.only) - {c['name'] for c in cases})
        if missing:
            # A case can vanish from the generated matrix when its source found no routable pair this run.
            print(f'--only names not in this run\'s matrix (source without a routable pair?): {missing}; pairs {ctx["pairs"]}', flush=True)
        cases = [c for c in cases if c['name'] in a.only]
    summary = {k: v for k, v in ctx.items() if k not in ('key', 'symbols', 'adapters')}
    print('context', json.dumps(summary, indent=1), flush=True)
    report, results = [], {}
    for c in cases:
        print(f'== {c["name"]}', flush=True)
        first = len(report)
        run_case(c, ctx, report, results)
        for r in report[first:]:  # a scenario appends the nested cases it ran after its own record
            print(f'  {r["case"]}:' if r is not report[first] else '  ', r['status'], r.get('error', ''), r.get('tx', ''), flush=True)
            for st, msg in r.get('checks', []):
                if st != 'PASS':
                    print('   ', st, msg, flush=True)
    out = a.out or 'deployments/live-e2e/report-%s-%s.json' % (a.mode, time.strftime('%Y%m%dT%H%M%SZ', time.gmtime()))
    os.makedirs(os.path.dirname(out), exist_ok=True)
    json.dump({'api': API, 'rpc': RPC, 'mode': a.mode, 'context': summary, 'ranAt': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
               'cases': report, 'apiRetries': API_RETRIES}, open(out, 'w'), indent=2)
    counts = {s: sum(1 for r in report if r['status'] == s) for s in ('PASS', 'FAIL', 'ERROR', 'SKIP')}
    counts['WARN'] = sum(1 for r in report for st, _ in r.get('checks', []) if st == 'WARN')
    counts['API_RETRIES'] = len(API_RETRIES)
    print(f'\n{counts}; report {out}')
    sys.exit(0 if counts['FAIL'] == 0 and counts['ERROR'] == 0 else 1)


if __name__ == '__main__':
    main()
