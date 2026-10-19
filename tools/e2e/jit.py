"""Independent sequential-JIT and failed-dispatch evidence checks."""
from routes import candidates, address


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def winner(quotes, threshold=0):
    require(bool(quotes) and quotes[0] is not None, 'JIT oracle baseline failed')
    best = 0
    for i, q in enumerate(quotes[1:], 1):
        if q is not None and q > quotes[best] and q * 10000 >= quotes[0] * (10000 + threshold):
            best = i
    return best


def linear_recipe(recipe):
    instructions = recipe['instructions']
    require(len(recipe['slots']) == len(instructions) + 1 and all(
        ins['input'] == i and ins['output'] == i + 1 and ins.get('amount', 'all') == 'all'
        and 'members' not in ins for i, ins in enumerate(instructions)),
        'sequential JIT oracle requires a linear ALL-input route')


def verify_oracle(recipe, amount, hops, records, adapters, tokens):
    linear_recipe(recipe)
    require(len(records) == len(recipe['instructions']), 'sequential oracle instruction count mismatch')
    if hops is not None:
        require(len(hops) == len(records), 'sequential oracle hop count mismatch')
    current = amount
    for i, (ins, row) in enumerate(zip(recipe['instructions'], records)):
        names = candidates(ins)
        require(row['instruction'] == i and int(row['amountIn']) == current,
                'sequential oracle input does not match previous actual output')
        require(row['tokenIn'] == address(tokens[recipe['tokens'][recipe['slots'][ins['input']]]])
                and row['tokenOut'] == address(tokens[recipe['tokens'][recipe['slots'][ins['output']]]]),
                'sequential oracle token mismatch')
        require([q['adapter'] for q in row['quotes']] == names, 'sequential oracle candidate inventory mismatch')
        quotes = [int(q['amountOut']) if q['amountOut'] is not None else None for q in row['quotes']]
        best = winner(quotes, ins.get('threshold', 0))
        chosen = adapters[names[best]]
        require(row['winner'] == best and row['adapterId'] == chosen['id'], 'sequential oracle winner mismatch')
        output = int(row['amountOut'])
        require(output > 0, 'sequential oracle requires positive actual output')
        if hops is not None:
            require(hops[i] == [i, best, chosen['id'], current, output],
                    'JIT hop differs from sequential state-aware oracle')
        current = output


def flatten(trace):
    yield trace
    for child in trace.get('calls', []):
        yield from flatten(child)


def verify_failed_dispatch(trace, expected_calls, adapters, injected_selector, pool_selector, expected_quotes=None):
    require(bool(expected_calls), 'failed JIT requires expected executor calls')
    addresses = {address(a['executor']) for a in adapters.values()}
    # V3 callbacks also delegate to the admitted executor. Count only swap dispatches;
    # a callback is part of its parent hop, not an attempted alternative/fallback.
    swap_selector = expected_calls[0]['input'][:10].lower()
    calls = [n for n in flatten(trace) if n.get('type', '').upper() == 'DELEGATECALL'
             and n.get('to', '').lower() in addresses and n.get('input', '').lower().startswith(swap_selector)]
    require(len(calls) == len(expected_calls), 'failed JIT attempted unexpected executor or fallback')
    for actual, expected in zip(calls, expected_calls):
        require(actual['to'].lower() == expected['executor'] and actual['input'].lower() == expected['input'].lower(),
                'failed JIT executor sequence or input mismatch')
    require(all(not n.get('error') for n in calls[:-1]), 'failed JIT prefix did not execute successfully')
    failed = calls[-1]
    require(failed.get('error') and failed.get('output', '').lower() == injected_selector.lower(),
            'winner did not reach the injected post-swap failure')
    pool_calls = [n for n in flatten(failed) if n.get('type', '').upper() == 'CALL'
                  and n.get('to', '').lower() == expected_calls[-1]['pool']
                  and n.get('input', '').lower().startswith(pool_selector.lower())]
    require(len(pool_calls) == 1 and not pool_calls[0].get('error'), 'winner did not complete the real pool swap')
    if expected_quotes is not None:
        require(bool(expected_quotes), 'failed JIT needs in-transaction quotes')
        quoters = {address(a['quoter']) for a in adapters.values()}
        selector = expected_quotes[0]['input'][:10].lower()
        actual_quotes = [n for n in flatten(trace) if n.get('type', '').upper() in ('CALL', 'STATICCALL')
                         and n.get('to', '').lower() in quoters and n.get('input', '').lower().startswith(selector)]
        require(len(actual_quotes) == len(expected_quotes), 'failed JIT quote call inventory mismatch')
        for actual, expected in zip(actual_quotes, expected_quotes):
            require(actual['to'].lower() == expected['quoter'] and actual['input'].lower() == expected['input'].lower(),
                    'failed JIT quote call input mismatch')
            if expected['amountOut'] is None:
                require(actual.get('error'), 'failed JIT unavailable quote unexpectedly succeeded')
            else:
                require(not actual.get('error') and actual.get('output', '').lower() ==
                        '0x' + int(expected['amountOut']).to_bytes(32, 'big').hex(),
                        'failed JIT quote return differs from independent witness')
