"""Trace oracles for controlled child OOG and adjacent parent-budget transactions."""
from jit import flatten
from routes import words


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def child_trace(trace, spec, adapters, quote_inputs, swap_input, quote_selector, swap_selector):
    fixture = adapters[spec['adapter']]
    nodes = list(flatten(trace))
    quoters = {a['quoter'] for a in adapters.values()}
    quotes = [n for n in nodes if n.get('to', '').lower() in quoters
              and n.get('input', '').startswith(quote_selector)]
    expected = ([adapters['moeClassic']['quoter']] if spec['optional'] else []) + [fixture['quoter']]
    require([n['to'].lower() for n in quotes] == expected
            and [n['input'] for n in quotes] == quote_inputs, 'child OOG quote sequence mismatch')
    exhausted = quotes[-1]
    require(exhausted.get('type') == ('STATICCALL' if fixture['quoteMode'] == 1 else 'CALL'),
            'child OOG quote mode mismatch')
    require('out of gas' in exhausted.get('error', '').lower()
            and exhausted.get('output', '0x') == '0x'
            and int(exhausted['gasUsed'], 16) == int(exhausted['gas'], 16),
            'child quoter did not exhaust its forwarded gas')
    if spec['optional']:
        # Optional candidates are quoted with exactly their registered budget.
        require(int(exhausted['gas'], 16) == fixture['quoteGasLimit'],
                'child quoter did not exhaust its registered gas budget')
    else:
        # The baseline quote is not capped; it receives the transaction's remaining gas.
        require(int(exhausted['gas'], 16) > fixture['quoteGasLimit'],
                'child quoter did not exhaust an uncapped baseline forward')
    if spec['optional']:
        require(not quotes[0].get('error') and len(words(quotes[0].get('output', '0x'))) == 1
                and words(quotes[0]['output'])[0] > 0, 'child OOG baseline quote did not succeed')
    dispatch = [n for n in nodes if n.get('type') == 'DELEGATECALL'
                and n.get('to', '').lower() in {a['executor'] for a in adapters.values()}
                and n.get('input', '').startswith(swap_selector)]
    require(len(dispatch) == int(spec['optional']), 'child OOG dispatch count mismatch')
    if spec['optional']:
        require(dispatch[0]['to'].lower() == adapters['moeClassic']['executor']
                and dispatch[0]['input'] == swap_input and not dispatch[0].get('error'),
                'child OOG did not execute healthy baseline')


def uncapped_trace(trace, quoter, quote_input, registered):
    """The baseline quote succeeded although the transaction could not fund its registered budget."""
    quotes = [n for n in flatten(trace) if n.get('to', '').lower() == quoter.lower() and n.get('input') == quote_input]
    require(len(quotes) == 1, 'uncapped baseline quote missing or repeated')
    quote = quotes[0]
    require(not quote.get('error') and len(words(quote.get('output', '0x'))) == 1 and words(quote['output'])[0] > 0,
            'uncapped baseline quote did not succeed')
    require(int(quote['gas'], 16) < registered, 'uncapped baseline quote was funded at its registered budget')


def adjacent(witness, gas_limit, failed):
    low, high = witness['lower'], witness['upper']
    require(high == low + 1 and 1_000_000 <= low < high <= 29_000_000,
            'gas threshold endpoints are not adjacent')
    require(gas_limit == (low if failed else high), 'gas threshold transaction used wrong endpoint')
    probes = witness['probes']
    require(any(p['gas'] == low and p['status'] == 'insufficient' for p in probes)
            and any(p['gas'] == high and p['status'] == 'success' for p in probes),
            'gas threshold probe endpoints missing')
