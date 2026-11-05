"""Packed route fixtures and an independent slot-accounting oracle (no RPC dependencies)."""


def check(condition):
    if not condition:
        raise AssertionError("hop ledger invariant violated")


def uint(value, width):
    if type(value) is not int or not 0 <= value < 1 << (8 * width):
        raise ValueError("integer does not fit encoded field")
    return value.to_bytes(width, "big")


def words(data):
    raw = bytes.fromhex(data.removeprefix("0x"))
    if len(raw) % 32:
        raise ValueError("non-word-aligned ABI result")
    return [int.from_bytes(raw[i:i + 32], "big") for i in range(0, len(raw), 32)]


def address(value):
    if isinstance(value, int):
        return "0x" + uint(value, 20).hex()
    raw = bytes.fromhex(value.removeprefix("0x"))
    if len(raw) != 20:
        raise ValueError("invalid address")
    return "0x" + raw.hex()


def candidates(ins):
    return ins.get("candidates", [ins.get("adapter")])


def encode(recipe, tokens, adapters):
    names, slots, instructions = recipe["tokens"], recipe["slots"], recipe["instructions"]
    if not names or not slots or not instructions or len(set(names)) != len(names):
        raise ValueError("empty or duplicate route tables")
    raw = uint(1, 1) + uint(len(names), 1) + uint(len(slots), 1) + uint(len(instructions), 2)
    raw += b"".join(bytes.fromhex(address(tokens[t])[2:]) for t in names)
    if any(type(s) is not int or not 0 <= s < len(names) for s in slots):
        raise ValueError("invalid token index")
    raw += bytes(slots)
    for ins in instructions:
        source, output = ins["input"], ins["output"]
        if not 0 <= source < len(slots) or not 0 <= output < len(slots):
            raise ValueError("invalid slot index")
        mode = {"all": 0, "bps": 1, "remainder": 2}[ins.get("amount", "all")]
        bps = ins.get("bps", 0)
        if (mode == 1 and not 1 <= bps <= 10000) or (mode != 1 and bps != 0):
            raise ValueError("invalid bps")
        members = ins.get("members", [])
        if "members" in ins and (len(members) < 2 or members != sorted(set(members)) or mode == 2):
            raise ValueError("invalid merge")
        if any(not 0 <= s < len(slots) or s == source for s in members):
            raise ValueError("invalid merge member")
        specs = candidates(ins)
        if not specs or specs[0] is None:
            raise ValueError("missing baseline")
        encoded = []
        for name in specs:
            a = adapters[name]
            data = bytes.fromhex(a["data"].removeprefix("0x"))
            if 'zeroDataBytes' in ins:
                if len(specs) != 1 or type(ins['zeroDataBytes']) is not int or not 0 <= ins['zeroDataBytes'] <= 65531:
                    raise ValueError("invalid opaque zero-data fixture")
                data = bytes(ins['zeroDataBytes'])
            encoded.append(uint(a["id"], 2) + uint(len(data), 2) + data)
        jit = len(specs) > 1 or ins.get("jit", False)
        payload = encoded[0]
        if jit:
            payload += uint(len(specs) - 1, 1) + b"".join(encoded[1:]) + uint(ins.get("threshold", 0), 2)
        raw += uint(int(jit), 1) + uint(int(bool(members)), 1) + uint(output, 1) + uint(len(payload), 2)
        raw += uint(source, 1) + uint(mode, 1) + uint(bps, 2)
        if members:
            raw += uint(len(members), 1) + bytes(members)
        raw += payload
    return "0x" + raw.hex()


def account_hops(recipe, amount, hops, adapters):
    """Rebuild frozen-base balances from logs, checking every consumption and terminal."""
    slots = {0: [amount, 0, False]}
    consumed = set()
    deltas = []
    position = 0
    for i, ins in enumerate(recipe["instructions"]):
        source, output = ins["input"], ins["output"]
        members = ins.get("members", [])
        if members:
            check(source not in slots)
            total = 0
            for member in members:
                base, used, closed = slots[member]
                check(not closed and member not in consumed and used == 0)
                check(recipe["slots"][member] == recipe["slots"][source])
                total += base
                slots[member][2] = True
                consumed.add(member)
            slots[source] = [total, 0, False]
        base, used, closed = slots[source]
        check(not closed and output not in slots)
        mode = ins.get("amount", "all")
        take = base * ins["bps"] // 10000 if mode == "bps" else base - used
        if mode == "all":
            check(used == 0 and source not in consumed)
        check(take <= base - used)
        slots[source] = [base, used + take, mode != "bps"]
        consumed.add(source)
        if take:
            hop = hops[position]
            position += 1
            index, winner, adapter_id, paid, received = hop
            choices = candidates(ins)
            check(index == i and winner < len(choices) and paid == take)
            check(adapters[choices[winner]]["id"] == adapter_id)
            a = adapters[choices[winner]]
            deltas.append((a, recipe["tokens"][recipe["slots"][source]],
                           recipe["tokens"][recipe["slots"][output]], paid, received))
        else:
            received = 0
        slots[output] = [received, 0, False]
    check(position == len(hops))
    terminal = [s for s in slots if s not in consumed]
    check(terminal and len(slots) == len(recipe["slots"]))
    check(all(slots[s][2] for s in consumed))
    output_token = recipe["tokens"][recipe["slots"][terminal[0]]]
    check(all(recipe["tokens"][recipe["slots"][s]] == output_token for s in terminal))
    return sum(slots[s][0] for s in terminal), deltas
