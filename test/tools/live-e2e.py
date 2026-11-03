#!/usr/bin/env python3
"""Offline tests for tools/live-e2e/run.py: event decoding, matrix generation and case bookkeeping.

No network, no cast: the pieces that talk to the API or the chain are exercised by the live run itself.
"""
import importlib.util
import json
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('live_e2e', ROOT / 'tools/live-e2e/run.py')
live = importlib.util.module_from_spec(spec)
spec.loader.exec_module(live)

TOPIC = '0xade5c342077d9b5d52e999f8993dc7236232d9fd57c961ed34179eadfe36f41a'
ROUTE_HASH = '0x' + 'ab' * 32
PAYER = '0x1521d8796334ff0a73a233b88f52cb65719dcca9'
RECIPIENT = '0xc06923500885064d8568ebaccb7743e0f083d7a6'


def w(value):
    return '%064x' % value


def w_addr(a):
    return a[2:].rjust(64, '0')


def settled_log(gross, fee, net, log_index=3):
    data = '0x' + ''.join([
        '78' * 32, 'ab' * 32, w_addr(PAYER), w_addr(RECIPIENT), w_addr(live.NATIVE),
        w_addr('0x03bef2a22971d49aaa5de4864ee4c9f23e34c1d2'), w(10 ** 15), '98' * 32,
        w_addr('0x03bef2a22971d49aaa5de4864ee4c9f23e34c1d2'), w(gross), w(fee), w(net)])
    return {'topics': [TOPIC, ROUTE_HASH, '0x' + w_addr(PAYER), '0x' + w_addr(RECIPIENT)], 'data': data, 'logIndex': hex(log_index)}


class DecodeSettled(unittest.TestCase):
    def test_decodes_every_field(self):
        s = live.decode_settled({'logs': [{'topics': ['0x' + '11' * 32], 'data': '0x'}, settled_log(531, 0, 531)]}, TOPIC)
        self.assertEqual(s['logIndex'], 3)
        self.assertEqual(s['routeHash'], ROUTE_HASH)
        self.assertEqual(s['payer'], PAYER)
        self.assertEqual(s['recipient'], RECIPIENT)
        self.assertEqual(s['tokenIn'], live.NATIVE)
        self.assertEqual((s['amountIn'], s['gross'], s['fee'], s['net']), (10 ** 15, 531, 0, 531))
        self.assertEqual(s['feePolicyHash'], '0x' + '98' * 32)

    def test_requires_exactly_one_settlement(self):
        with self.assertRaises(live.Fail):
            live.decode_settled({'logs': []}, TOPIC)
        with self.assertRaises(live.Fail):
            live.decode_settled({'logs': [settled_log(1, 0, 1), settled_log(2, 0, 2)]}, TOPIC)


def context():
    return {
        'chainId': '5003', 'router': '0x4e26ef669cb7c33d6c8b4aa6ef049111d889c514', 'altRecipient': RECIPIENT,
        'sources': {'agni-v3': 9, 'fluxion-v3': 10, 'merchantmoe-classic': 7},
        'symbols': {'USDC': '0x03bef2a22971d49aaa5de4864ee4c9f23e34c1d2', 'USDT': '0x086b0627e9a8ce9cfd9e76e917954284097b2a94',
                    'USD1': '0x043e596aaa593be69c1076090010b5b03c71c4a6', 'MOE': '0x10cce99853b8381fcc7ed089dbe0aaf76032d478'},
        'pairs': {'agni-v3': 'USDC', 'merchantmoe-classic': 'MOE'},
    }


class Matrix(unittest.TestCase):
    def test_full_matrix_covers_every_source_and_kind(self):
        cases = live.build_matrix(context(), 'full')
        names = [c['name'] for c in cases]
        self.assertEqual(len(names), len(set(names)), 'case names are unique')
        for tag in ('agni', 'moe-classic'):
            for suffix in ('fixed', 'jit', 'erc20-to-native', 'erc20-to-erc20', 'size-100000000000000', 'size-10000000000000000'):
                self.assertIn(f'{tag}-{suffix}', names)
        self.assertIn('fluxion-no-pair', names)
        fixed = next(c for c in cases if c['name'] == 'agni-fixed')
        self.assertEqual(fixed['constraints']['excludedSources'], ['fluxion-v3', 'merchantmoe-classic'])
        self.assertEqual(fixed['expectSources'], ['agni-v3'])
        kinds = {c.get('kind', 'swap') for c in cases}
        self.assertTrue({'swap', 'swap-or-noroute', 'quote-error', 'prepare-error', 'send-revert', 'prepare-twice', 'projection-list',
                         'jit-direct', 'concurrent', 'sources-vs-registry', 'tokens-vs-chain', 'system-info', 'projection-pagination'} <= kinds)
        self.assertNotIn('quote-only', kinds)
        self.assertFalse([n for n in names if n.startswith('governance-')], 'governance scenarios only when requested')
        self.assertTrue(set(kinds) - {'swap', 'swap-or-noroute', 'quote-error', 'prepare-error', 'send-revert', 'prepare-twice',
                                      'projection-list', 'skip', 'quote-only'} <= set(live.SPECIAL_KINDS), 'every special kind has a handler')
        json.dumps(cases)

    def test_governance_scenarios_follow_the_flag(self):
        ctx = dict(context(), governance=['pause', 'adapter'])
        names = [c['name'] for c in live.build_matrix(ctx, 'full')]
        self.assertEqual([n for n in names if n.startswith('governance-')], ['governance-pause', 'governance-adapter'])

    def test_dry_matrix_quotes_large_sizes_without_broadcasting(self):
        cases = live.build_matrix(context(), 'dry')
        sizes = [c for c in cases if c['name'].startswith('agni-size-')]
        self.assertTrue(sizes and all(c['kind'] == 'quote-only' for c in sizes))
        self.assertIn('agni-size-10000000000000000000', [c['name'] for c in sizes])

    def test_round_trip_takes_its_amount_from_the_fixed_case(self):
        c = next(c for c in live.build_matrix(context(), 'full') if c['name'] == 'agni-erc20-to-native')
        self.assertEqual(c['amountFrom'], ('agni-fixed', 0.5))
        self.assertEqual(c['tokenOut'], live.NATIVE)


class AddedSources(unittest.TestCase):
    WETH = '0xc2f9fa71584ce6f45a3f4e4dbe1d9386a776fb2f'

    def ctx(self):
        ctx = context()
        ctx['sources'] = dict(ctx['sources'], **{'mantle-propamm': 13})
        ctx['symbols'] = dict(ctx['symbols'], WETH=self.WETH)
        ctx['erc20Pairs'] = {'mantle-propamm': ('USDT', 'WETH')}
        return ctx

    def test_source_without_native_market_runs_from_a_stablecoin_after_the_native_blocks(self):
        cases = live.build_matrix(self.ctx(), 'full')
        names = [c['name'] for c in cases]
        self.assertEqual(len(names), len(set(names)))
        for suffix in ('erc20-fixed', 'erc20-jit', 'erc20-back'):
            self.assertIn(f'mantle-propamm-{suffix}', names)
        self.assertNotIn('mantle-propamm-no-pair', names)
        fixed = next(c for c in cases if c['name'] == 'mantle-propamm-erc20-fixed')
        self.assertEqual((fixed['tokenIn'], fixed['tokenOut'], fixed['amountIn']),
                         (context()['symbols']['USDT'], self.WETH, live.ERC20_AMOUNT))
        self.assertEqual(fixed['expectSources'], ['mantle-propamm'])
        self.assertNotIn('mantle-propamm', fixed['constraints']['excludedSources'])
        self.assertEqual(next(c for c in cases if c['name'] == 'mantle-propamm-erc20-back')['amountFrom'],
                         ('mantle-propamm-erc20-fixed', 0.5))
        # A JIT leg needs a same-pair AMM baseline: the JIT cases exclude nothing and only check the candidate source.
        jit = next(c for c in cases if c['name'] == 'mantle-propamm-erc20-jit')
        self.assertEqual(jit['constraints'], {'allowJit': True})
        self.assertEqual((jit['jitSourceIfAny'], jit['kind']), ('mantle-propamm', 'swap-or-noroute'))
        large = next(c for c in cases if c['name'] == 'mantle-propamm-jit-large-quote')
        self.assertEqual((large['kind'], large['amountIn'], large['jitSourceIfAny']), ('quote-only', live.JIT_QUOTE_AMOUNT, 'mantle-propamm'))
        # The stablecoin it spends comes from the native cases, so those run first.
        self.assertLess(names.index('agni-erc20-to-erc20'), names.index('mantle-propamm-erc20-fixed'))

    def test_backend_jit_case_needs_a_jit_capable_source_and_weth(self):
        ctx = self.ctx()
        ctx['models'] = {'mantle-propamm': 'propamm', 'agni-v3': 'univ3'}
        case = next(c for c in live.build_matrix(ctx, 'full') if c['name'] == 'backend-jit-native-weth')
        self.assertEqual((case['tokenIn'], case['tokenOut'], case['amountIn']), (live.NATIVE, self.WETH, live.JIT_NATIVE_AMOUNT))
        self.assertEqual((case['constraints'], case['jitSourceIfAny']), ({'allowJit': True}, ['mantle-propamm']))
        self.assertTrue(case['warnWithoutJit'])
        ctx['models'] = {'agni-v3': 'univ3'}
        self.assertNotIn('backend-jit-native-weth', [c['name'] for c in live.build_matrix(ctx, 'full')])

    def test_single_hop_backend_jit_is_funded_and_waits_for_a_one_leg_jit_route(self):
        ctx = self.ctx()
        ctx['models'] = {'mantle-propamm': 'propamm'}
        cases = live.build_matrix(ctx, 'full')
        names = [c['name'] for c in cases]
        fund = next(c for c in cases if c['name'] == 'backend-jit-fund-single')
        hop = next(c for c in cases if c['name'] == 'backend-jit-single-hop')
        self.assertLess(names.index('backend-jit-fund-single'), names.index('backend-jit-single-hop'))
        self.assertEqual((fund['tokenIn'], fund['tokenOut'], fund['amountIn']), (live.NATIVE, context()['symbols']['USDT'], live.JIT_FUND_NATIVE))
        self.assertEqual((hop['tokenIn'], hop['tokenOut'], hop['amountFrom']), (context()['symbols']['USDT'], self.WETH, ('backend-jit-fund-single', 1.0)))
        self.assertEqual((hop['constraints'], hop['jitSourceIfAny'], hop['awaitSingleJit']['attempts']), ({'allowJit': True}, ['mantle-propamm'], 30))
        ctx['erc20Pairs'] = {}
        self.assertNotIn('backend-jit-single-hop', [c['name'] for c in live.build_matrix(ctx, 'full')])

    def test_single_jit_route_shape(self):
        self.assertTrue(live.is_single_jit({'legs': [{'jit': True}]}))
        self.assertFalse(live.is_single_jit({'legs': [{'jit': False}]}))
        self.assertFalse(live.is_single_jit({'legs': [{'jit': True}, {'jit': False}]}))
        self.assertFalse(live.is_single_jit({'legs': []}))

    def test_without_any_pair_the_source_is_skipped(self):
        ctx = self.ctx()
        ctx['erc20Pairs'] = {}
        self.assertIn('mantle-propamm-no-pair', [c['name'] for c in live.build_matrix(ctx, 'full')])

    def test_payload_encoding_by_pool_model(self):
        ctx = {'models': {'mantle-propamm': 'propamm', 'merchantmoe-classic': 'univ2', 'x': 'curve'}}
        for model in ('propamm', 'mantle-propamm', 'PropAMM', 'prop_amm', 'univ2'):
            self.assertTrue(live.empty_payload_model(model), model)
        for model in ('univ3', 'lb'):
            self.assertFalse(live.empty_payload_model(model), model)
        self.assertEqual(live.leg_payload(ctx, {'source': 'mantle-propamm', 'pool': '0x' + '00' * 20}), '')
        self.assertEqual(live.leg_payload(ctx, {'source': 'merchantmoe-classic', 'pool': '0x' + '00' * 20}), '')
        with self.assertRaises(live.Fail):
            live.leg_payload(ctx, {'source': 'x', 'pool': '0x' + '00' * 20})


class RouteAndHops(unittest.TestCase):
    WMNT = '0x19f5557e23e9914a18239990f6c70d68fdf0ded5'
    USDT = '0x086b0627e9a8ce9cfd9e76e917954284097b2a94'

    def test_jit_route_layout_matches_the_decoder(self):
        route = live.encode_jit_route(self.WMNT, self.USDT, [
            {'adapterId': 9, 'payload': '000bb8'}, {'adapterId': 12, 'payload': '0001f4'}, {'adapterId': 8, 'payload': '0019'}], 25)
        body = route[2:]
        self.assertEqual(body[:10], '0102020001')  # version, 2 tokens, 2 slots, 1 instruction
        self.assertEqual(body[10:90], self.WMNT[2:] + self.USDT[2:])
        self.assertEqual(body[90:94], '0001')  # slot tokens
        payload = '0009' '0003' '000bb8' '02' '000c' '0003' '0001f4' '0008' '0002' '0019' '0019'
        self.assertEqual(body[94:], '01' '00' '01' + '%04x' % (len(payload) // 2) + '00' '00' '0000' + payload)
        # The SwapSmoke route of the Sepolia deployment (opcode 0, adapter 1, no payload) differs from a one-candidate
        # JIT route only by the opcode and the JIT tail (count 0, minImprovementBps 0).
        smoke_tail = '00' '00' '01' '0004' '00' '00' '0000' + '0001' '0000'
        one = live.encode_jit_route(self.WMNT, self.USDT, [{'adapterId': 1, 'payload': ''}])
        self.assertTrue(one.endswith('01' '00' '01' '0007' '00' '00' '0000' + '0001' '0000' + '00' + '0000'))
        self.assertEqual(len(one[2:]) - len(smoke_tail), 94 + 3 * 2)

    def test_decode_hops_reads_every_field_in_order(self):
        topic = '0x' + 'cd' * 32
        data = '0x' + w(0) + w(1) + w(12) + w(10 ** 15) + w(531)
        hops = live.decode_hops({'logs': [{'topics': ['0x' + '11' * 32], 'data': '0x'}, {'topics': [topic], 'data': data}]}, topic)
        self.assertEqual(hops, [{'instruction': 0, 'candidate': 1, 'adapterId': 12, 'amountIn': 10 ** 15, 'amountOut': 531}])


class Bookkeeping(unittest.TestCase):
    def test_expect_records_and_raises(self):
        checks = []
        live.expect(True, 'ok', checks)
        with self.assertRaises(live.Fail):
            live.expect(False, 'bad', checks)
        live.warn(False, 'soft', checks)
        self.assertEqual(checks, [('PASS', 'ok'), ('FAIL', 'bad'), ('WARN', 'soft')])

    def test_skip_and_dependency_cases_do_not_touch_the_network(self):
        report, results = [], {}
        live.run_case({'name': 'x', 'kind': 'skip', 'note': 'n'}, {'sender': PAYER, 'key': 'k', 'mode': 'full'}, report, results)
        live.run_case({'name': 'y', 'tokenIn': live.NATIVE, 'tokenOut': PAYER, 'amountFrom': ('missing', 0.5)},
                      {'sender': PAYER, 'key': 'k', 'mode': 'full', 'chainId': '5003'}, report, results)
        live.run_case({'name': 'z', 'kind': 'concurrent'}, {'sender': PAYER, 'key': 'k', 'mode': 'dry'}, report, results)
        live.run_case({'name': 'g', 'kind': 'governance-pause'}, {'sender': PAYER, 'key': 'k', 'mode': 'dry'}, report, results)
        self.assertEqual([r['status'] for r in report], ['SKIP', 'SKIP', 'SKIP', 'SKIP'])


class Transport(unittest.TestCase):
    def setUp(self):
        self.saved = (live.urllib.request.urlopen, live.time.sleep, live.api)
        live.time.sleep = lambda s: None
        live.API_RETRIES.clear()

    def tearDown(self):
        live.urllib.request.urlopen, live.time.sleep, live.api = self.saved
        live.API_RETRIES.clear()
        live.LAST_CALL.clear()

    def test_a_retried_call_is_logged_with_its_delay(self):
        class Response:
            status, headers = 200, {'Cache-Control': 'no-store'}
            def read(self): return b'{"ok": true}'
            def __enter__(self): return self
            def __exit__(self, *a): return False
        calls = []

        def urlopen(req, timeout):
            calls.append(req.get_header('X-request-id'))
            if len(calls) == 1:
                raise live.urllib.error.URLError('EOF occurred in violation of protocol')
            return Response()
        live.urllib.request.urlopen = urlopen
        self.assertEqual(live.api('POST', '/v1/prepare/swap', {'quoteId': 'q'}), (200, {'ok': True}))
        self.assertEqual(live.LAST_CALL['attempts'], 2)
        self.assertEqual(len(live.API_RETRIES), 1)
        retry = live.API_RETRIES[0]
        self.assertEqual((retry['path'], retry['attempt'], retry['nextInSeconds'], retry['requestId']), ('/v1/prepare/swap', 1, 10, calls[0]))
        self.assertIn('URLError', retry['reason'])

    def test_a_paused_router_answer_is_not_retried_but_overload_is(self):
        def responder(bodies):
            def urlopen(req, timeout):
                body = bodies.pop(0)
                raise live.urllib.error.HTTPError(req.full_url, 503, 'unavailable', {'Retry-After': '1'},
                                                  __import__('io').BytesIO(json.dumps(body).encode()))
            return urlopen
        live.urllib.request.urlopen = responder([{'reason': 'ENTRY_UNAVAILABLE'}])
        self.assertEqual(live.api('POST', '/v1/quote', {})[0], 503)
        self.assertEqual((live.LAST_CALL['attempts'], len(live.API_RETRIES)), (1, 0))
        live.urllib.request.urlopen = responder([{'reason': 'OVERLOADED'}, {'reason': 'ENTRY_UNAVAILABLE'}])
        self.assertEqual(live.api('POST', '/v1/quote', {})[1]['reason'], 'ENTRY_UNAVAILABLE')
        self.assertEqual((live.LAST_CALL['attempts'], len(live.API_RETRIES)), (2, 1))

    def test_await_single_jit_requotes_until_the_route_is_one_jit_leg(self):
        legs = [[{'source': 'fusionx-v3', 'jit': False, 'pool': '0x00'}],
                [{'source': 'mantle-propamm', 'jit': True, 'jitSource': 'mantle-propamm', 'pool': '0x01'}]]

        def api(method, path, body=None):
            return 200, {'quote': {'quoteId': 'q', 'routeHash': '0x', 'expiresAt': '2999-01-01T00:00:00Z',
                                   'amounts': {'netOut': '5', 'protocolFee': '0', 'grossOut': '5'}, 'solve': {'blockNumber': '1'},
                                   'legs': legs.pop(0), 'fee': {'policyHash': '0xfee'}}}
        live.api = api
        report = []
        ctx = {'sender': PAYER, 'key': 'k', 'mode': 'dry', 'chainId': '5003', 'feePolicyHash': '0xfee'}
        live.run_case({'name': 'j', 'kind': 'quote-only', 'tokenIn': live.NATIVE, 'tokenOut': PAYER, 'amountIn': '1',
                       'constraints': {'allowJit': True}, 'jitSourceIfAny': ['mantle-propamm'],
                       'awaitSingleJit': {'attempts': 5, 'intervalSeconds': 0}}, ctx, report, {})
        self.assertEqual((report[0]['status'], report[0]['quoteAttempts']), ('PASS', 2))
        self.assertEqual(report[0]['legs'], ['mantle-propamm:0x01:jit'])

    def test_past_reads_nanosecond_api_timestamps(self):
        self.assertTrue(live.past('2000-01-01T00:00:00.123456789Z'))
        self.assertFalse(live.past('2999-01-01T00:00:00.5Z'))
        self.assertFalse(live.past(None))
        self.assertFalse(live.past('not a time'))

    def test_a_prepare_held_past_the_quote_expiry_requotes_once_then_errors(self):
        quotes = []

        def api(method, path, body=None):
            if path == '/v1/quote':
                quotes.append(body)
                return 200, {'quote': {'quoteId': f'q{len(quotes)}', 'routeHash': '0x', 'expiresAt': '2000-01-01T00:00:00Z',
                                       'amounts': {'netOut': '5', 'protocolFee': '0', 'grossOut': '5'}, 'solve': {'blockNumber': '1'},
                                       'legs': [], 'fee': {'policyHash': '0xfee'}}}
            live.LAST_CALL.update({'attempts': 4, 'seconds': 250.0})
            return 404, {'reason': 'QUOTE_NOT_FOUND'}
        live.api = api
        report = []
        ctx = {'sender': PAYER, 'key': 'k', 'mode': 'dry', 'chainId': '5003', 'feePolicyHash': '0xfee'}
        live.run_case({'name': 'p', 'kind': 'prepare-error', 'tokenIn': live.NATIVE, 'tokenOut': PAYER, 'amountIn': '1',
                       'expectStatus': [400], 'expectReason': ['VALIDATOR']}, ctx, report, {})
        self.assertEqual(len(quotes), 2, 'one re-quote')
        self.assertEqual(len(report), 1, 'the delayed attempt is replaced, not reported')
        self.assertEqual(report[0]['status'], 'ERROR')
        self.assertIn('transport retries', report[0]['error'])


if __name__ == '__main__':
    sys.exit(unittest.main(verbosity=1))
