"""Explicit packed-route corruptions; error expectations follow decoder/validator order."""
KINDS = ('empty', 'version-only', 'version', 'token-index', 'slot-index', 'zero-bps',
         'over-bps', 'duplicate-token', 'duplicate-output', 'consumed-slot',
         'duplicate-merge', 'unclosed-split', 'payload-junk', 'truncated-payload')


def corrupt(route, kind):
    b = bytearray.fromhex(route[2:])
    slots = 5 + b[1] * 20
    cursor = slots + b[2]
    starts = []
    for _ in range(int.from_bytes(b[3:5], 'big')):
        starts.append(cursor)
        payload = int.from_bytes(b[cursor + 3:cursor + 5], 'big')
        cursor += 9
        if b[starts[-1] + 1] == 1:
            cursor += 1 + b[cursor]
        cursor += payload
    first = starts[0]
    error, args = 'MalformedRoute(uint256)', []
    if kind == 'empty': b = bytearray(); args = [0]
    elif kind == 'version-only': b = b[:1]; args = [1]
    elif kind == 'version': b[0] = 2; error, args = 'UnsupportedFormat(uint8)', [2]
    elif kind == 'token-index': b[slots] = b[1]; args = [slots]
    elif kind == 'slot-index': b[first + 2] = b[2]; args = [first + 2]
    elif kind in ('zero-bps', 'over-bps', 'unclosed-split'):
        b[first + 6] = 1
        b[first + 7:first + 9] = {'zero-bps': 0, 'over-bps': 10001, 'unclosed-split': 5000}[kind].to_bytes(2, 'big')
        args = [first + 7]
        if kind == 'unclosed-split': error, args = 'InvalidConsumption(uint256)', [0]
    elif kind == 'duplicate-token': b[25:45] = b[5:25]; error = 'InvalidTokenTable()'
    elif kind == 'duplicate-output': b[starts[1] + 2] = b[first + 2]; error, args = 'InvalidSlot(uint256)', [b[first + 2]]
    elif kind == 'consumed-slot': b[starts[1] + 5] = 0; error, args = 'InvalidConsumption(uint256)', [0]
    elif kind == 'duplicate-merge':
        merge = starts[-1]
        if b[merge + 1] != 1 or b[merge + 9] < 2: raise ValueError('merge corruption needs a merge fixture')
        b[merge + 11] = b[merge + 10]; error = 'InvalidMerge()'
    elif kind == 'payload-junk':
        if len(starts) != 1: raise ValueError('payload corruption requires one instruction')
        args = [len(b)]
        b[first + 3:first + 5] = (int.from_bytes(b[first + 3:first + 5], 'big') + 1).to_bytes(2, 'big')
        b.append(0)
    elif kind == 'truncated-payload': b = b[:-1]; args = [first + 9]
    else: raise ValueError('unknown route corruption')
    return '0x' + b.hex(), error, args
