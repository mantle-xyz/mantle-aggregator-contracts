"""Read resource fields from submitted packed bytes, independently of recipe construction."""

GETTERS = {'instructions': 'MAX_INSTRUCTIONS()', 'candidates': 'MAX_JIT_CANDIDATES()',
           'merge': 'MAX_MERGE_INPUTS()', 'routeBytes': 'MAX_ROUTE_BYTES()'}


def verify_quotes(trace, expected, adapters, quote_selector, swap_selector):
    from jit import flatten
    from routes import words
    nodes = list(flatten(trace))
    calls = [n for n in nodes if n.get('to', '').lower() in
             {a['quoter'] for a in adapters.values()} and n.get('input', '').startswith(quote_selector)]
    observed = [(n['to'].lower(), n['input']) for n in calls]
    if observed != expected or any(n.get('error') or len(words(n.get('output', '0x'))) != 1
                                  or words(n['output'])[0] <= 0 for n in calls):
        raise RuntimeError('gas budget quote prefix differs from expectation')
    if any(n.get('type') == 'DELEGATECALL' and n.get('to', '').lower() in
           {a['executor'] for a in adapters.values()} and n.get('input', '').startswith(swap_selector)
           for n in nodes):
        raise RuntimeError('gas budget failure dispatched a swap executor')


def inspect(route):
    raw = bytes.fromhex(route.removeprefix('0x'))
    def number(offset, size=1):
        if offset + size > len(raw):
            raise ValueError('truncated resource fixture')
        return int.from_bytes(raw[offset:offset + size], 'big')
    count = number(3, 2)
    cursor = 5 + number(1) * 20 + number(2)
    fields = {'instructions': [(3, count)], 'candidates': [], 'merge': [],
              'routeBytes': [(0, len(raw))]}
    for _ in range(count):
        opcode, mode, payload_size = number(cursor), number(cursor + 1), number(cursor + 3, 2)
        cursor += 9
        if mode == 1:
            members = number(cursor)
            fields['merge'].append((cursor, members))
            cursor += 1 + members
        if opcode == 1:
            pos = cursor + 4 + number(cursor + 2, 2)
            fields['candidates'].append((pos, number(pos)))
        cursor += payload_size
    return fields


def malformed(route, dimension, value):
    """Create a complete zero-instruction table or a merge with too few members."""
    raw = bytearray.fromhex(route[2:])
    if dimension == 'instructions' and value == 0:
        raw[3:5] = b'\x00\x00'
        raw = raw[:5 + raw[1] * 20 + raw[2]]
        offset = 3
    elif dimension == 'merge' and value in (0, 1):
        offset, old = inspect(route)['merge'][-1]
        raw[offset] = value
        del raw[offset + 1 + value:offset + 1 + old]
    else:
        raise ValueError('unsupported malformed resource fixture')
    return '0x' + raw.hex(), offset


def verify(route, boundary, live_limit):
    dimension = boundary['dimension']
    if live_limit != boundary['limit']:
        raise RuntimeError('resource limit differs from release expectation')
    values = [v for _, v in inspect(route)[dimension]]
    if not values or max(values) != boundary['value']:
        raise RuntimeError('resource boundary was not exercised')
