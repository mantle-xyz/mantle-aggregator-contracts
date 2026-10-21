"""Governed delay boundaries and stored floors, with replayable mined evidence."""
import copy
from authorization import controls, IMPLEMENTATION_SLOT
from upgrades import INITIALIZABLE, ZERO, word
from jit import flatten

SLOTS = {'router': int('085207670290df59a4c6fc587afcd78e0c400ebee70d958f9479b3122ccfb800', 16),
         'registry': int('17ef8dfa248f7b8897c6615b08de0af98a0b3dcdeb91fe43883ce891d7ba8b00', 16)}
LABELS = {'boundary': ['early', 'ready'],
          'floor': ['lower', 'floor-blocked', 'raise', 'floor-retry']}
KINDS = tuple(k + '-' + t for k in SLOTS for t in LABELS)
INVALID = {'floor-blocked'}
ROLE = {'early', 'ready', 'floor-blocked', 'floor-retry'}


def require(value, message):
    if not value: raise RuntimeError(message)


def payload(a, abi):
    label, delay = a['label'], a['configuredDelay']
    if label in ROLE:
        return (abi('setRoles(address,address)', a['operator'], a['newGuardian']) if a['kind'] == 'router'
                else abi('setGuardian(address)', a['newGuardian']))
    require(label in ('lower', 'raise'), 'delay label without payload')
    return abi('updateDelay(uint256)', delay - 1 if label == 'lower' else delay + 1)


def error_data(a, abi):
    if a['label'] == 'early':
        return abi('TimelockUnexpectedOperationState(bytes32,bytes32)', a['operation'], word(4))
    return abi('InvalidGovernance()') if a['label'] in INVALID else None


def verify(a, tx, schedule_tx, abi, keccak):
    label = a['label']; require(label in LABELS[a['variant']], 'delay label mismatch')
    success = label not in INVALID and label != 'early'
    receipt, mined = tx['receipt'], tx['transaction']
    require(int(receipt['status'], 16) == int(success), 'delay mined status mismatch')
    require(a['transactionHash'] == receipt['transactionHash'] == mined['hash']
            and tx['canonicalBlockHash'] == receipt['blockHash'] == mined['blockHash']
            and receipt['blockNumber'] == mined['blockNumber']
            and receipt['transactionIndex'] == mined['transactionIndex'], 'delay receipt identity mismatch')
    require(mined['from'].lower() == a['sender'] and mined['to'].lower() == a['wallet']
            and mined['input'] == a['outerData'] and int(mined['value'], 16) == 0
            and int(mined['chainId'], 16) == 5000 and int(mined['gas'], 16) == 29000000
            and a['nonceAfter'] == int(mined['nonce'], 16) + 1, 'delay transaction identity mismatch')
    target = a['timelock'] if label in ('lower', 'raise') else a['proxy']
    args = (target, 0, payload(a, abi), ZERO, a['salt'])
    operation = keccak('0x' + abi('f(address,uint256,bytes,bytes32,bytes32)', *args)[10:])
    require(a['operation'] == operation, 'delay operation binding mismatch')
    execute = abi('execute(address,uint256,bytes,bytes32,bytes32)', *args)
    require(a['outerData'] == abi('execute(address,bytes)', a['timelock'], execute), 'delay calldata binding mismatch')
    schedule_data = abi('schedule(address,uint256,bytes,bytes32,bytes32,uint256)', *args, a['scheduledDelay'])
    st, sr = schedule_tx['transaction'], schedule_tx['receipt']
    require(st['input'] == abi('execute(address,bytes)', a['timelock'], schedule_data)
            and st['to'].lower() == a['wallet'] and st['from'].lower() == a['sender']
            and int(sr['status'], 16) == 1 and st['hash'] == sr['transactionHash'] == a['scheduleHash']
            and st['blockHash'] == sr['blockHash'] == schedule_tx['canonicalBlockHash'], 'delay schedule binding mismatch')
    for block, timestamp, transaction in ((a['minedBlock'], a['minedAt'], mined),
                                           (a['scheduleBlock'], a['scheduledAt'], st)):
        require(block['hash'] == transaction['blockHash'] and block['number'] == transaction['blockNumber']
                and int(block['timestamp'], 16) == timestamp
                and block['transactions'][int(transaction['transactionIndex'], 16)] == transaction['hash'],
                'delay block timestamp binding mismatch')
    require(a['scheduledDelay'] > 0 and a['readyAt'] == a['scheduledAt'] + a['scheduledDelay'], 'delay scheduled timestamp mismatch')
    logs = [l for l in sr['logs'] if l['address'].lower() == a['timelock'] and l['topics'][0] == keccak('CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)')]
    expected_event = '0x' + abi('f(address,uint256,bytes,bytes32,uint256)', target, 0, payload(a, abi), ZERO, a['scheduledDelay'])[10:]
    require(len(logs) == 1 and logs[0]['topics'][1:] == [operation, word(0)] and logs[0]['data'] == expected_event,
            'delay schedule event mismatch')
    if label in ('early', 'ready'):
        require(a['scheduledDelay'] == a['configuredDelay']
                and a['minedAt'] == a['readyAt'] - int(label == 'early'), 'delay exact boundary missing')
    else:
        require(a['minedAt'] >= a['readyAt'], 'delay executed before maturity')
    calls = list(flatten(tx['trace']))
    require(any(n.get('type') == 'CALL' and n.get('to', '').lower() == a['timelock'] and n.get('input') == execute for n in calls),
            'delay Timelock call missing')
    dispatched = [n for n in calls if n.get('type') == 'CALL' and n.get('to', '').lower() == target and n.get('input') == payload(a, abi)]
    require(len(dispatched) == int(label != 'early'), 'delay target dispatch mismatch')
    expected = copy.deepcopy(a['stateBefore'])
    require(expected['initialized'] == word(1), 'delay initializer version changed')
    require(int(expected['prefix'][0], 16) == int(a['timelock'], 16), 'delay governance binding mismatch')
    prefix = expected['prefix']; floor_index = 3 if a['kind'] == 'router' else 4
    require(int(prefix[floor_index], 16) == a['configuredDelay'], 'delay stored floor mismatch')
    if label == 'floor-blocked':
        require(expected['liveDelay'] == a['configuredDelay'] - 1, 'delay reduced floor not exercised')
    if label == 'floor-retry':
        require(expected['liveDelay'] == a['configuredDelay'] + 1, 'delay raised floor not exercised')
    if success:
        if label in ROLE:
            index = 2 if a['kind'] == 'router' else 1
            prefix[index] = word((int(prefix[index], 16) >> 160 << 160) | int(a['newGuardian'], 16))
            expected['controls'][a['proxy'] + ':guardian():()'] = word(int(a['newGuardian'], 16))
        elif label in ('lower', 'raise'):
            expected['liveDelay'] = a['configuredDelay'] - 1 if label == 'lower' else a['configuredDelay'] + 1
    else:
        require(tx['trace'].get('output') == error_data(a, abi), 'delay exact revert mismatch')
        require(not receipt['logs'], 'delay reverted logs retained')
    require(a['stateAfter'] == expected, 'delay preserved state mismatch')
    require(a['operationBefore'] == [int(a['observedAtBefore'] >= a['readyAt']), 0]
            and a['operationAfter'] == ([0, 1] if success else [int(a['minedAt'] >= a['readyAt']), 0]), 'delay operation status mismatch')
    require(a['walletNonceAfter'] == a['walletNonceBefore'] + int(success), 'delay wallet nonce mismatch')
    balance = copy.deepcopy(a['before'])
    balance['nativeBalances'][a['sender']] = str(int(balance['nativeBalances'][a['sender']]) - int(receipt['gasUsed'], 16) * int(receipt['effectiveGasPrice'], 16))
    require(balance == a['after'], 'delay observed funds changed')
    require(a['executionActive'] == 0, 'delay execution context active')


def state(r, req, a):
    slot = SLOTS[a['kind']]
    return {'prefix': [r.rpc('eth_getStorageAt', [a['proxy'], hex(slot+i), 'latest']) for i in range(4 if a['kind']=='router' else 5)],
            'implementation': r.rpc('eth_getStorageAt', [a['proxy'], IMPLEMENTATION_SLOT, 'latest']),
            'initialized': r.rpc('eth_getStorageAt', [a['proxy'], INITIALIZABLE, 'latest']),
            'proxyCode': r.hash(r.rpc('eth_getCode', [a['proxy'], 'latest'])),
            'liveDelay': r.number(r.timelock, 'getMinDelay()'), 'controls': controls(r, req, [])}


def schedule(r, a):
    target = r.timelock if a['label'] in ('lower', 'raise') else a['proxy']
    salt = r.hash('0x' + (r.group + ':' + a['label']).encode().hex())
    args = (target, 0, payload(a, r.abi), ZERO, salt)
    delay = r.number(r.timelock, 'getMinDelay()')
    receipt = r.wallet(r.gov, r.gov_owners, r.timelock, r.abi('schedule(address,uint256,bytes,bytes32,bytes32,uint256)', *args, delay), 'delay-schedule-'+a['label'])
    operation = r.view(r.timelock, 'hashOperation(address,uint256,bytes,bytes32,bytes32)', *args)
    return dict(salt=salt, operation=operation, scheduledDelay=delay, scheduleHash=receipt['transactionHash'],
                scheduledAt=int(r.rpc('eth_getBlockByNumber', [receipt['blockNumber'], False])['timestamp'], 16),
                scheduleBlock=r.rpc('eth_getBlockByNumber', [receipt['blockNumber'], False]),
                readyAt=r.number(r.timelock, 'getTimestamp(bytes32)', operation),
                outerData=r.abi('execute(address,bytes)', r.timelock, r.abi('execute(address,uint256,bytes,bytes32,bytes32)', *args)))


def attempt(r, req, a, plan=None, exact=False, renew=True):
    a = dict(a, **(plan or schedule(r, a)))
    # Wallet approvals are nonce-bound. Always renew after intervening governed actions.
    execute = a['outerData']
    target = r.timelock if a['label'] in ('lower', 'raise') else a['proxy']
    inner = r.abi('execute(address,uint256,bytes,bytes32,bytes32)', target, 0, payload(a, r.abi), ZERO, a['salt'])
    for owner in r.gov_owners if renew else []:
        r.send(owner, r.gov, r.abi('approve(address,bytes)', r.timelock, inner), label='delay-approve')
    when = a['readyAt'] - int(a['label'] == 'early')
    now = int(r.rpc('eth_getBlockByNumber', ['latest', False])['timestamp'], 16)
    if exact or when > now:
        require(when >= now, 'cannot mine exact delay boundary after it has passed')
        r.rpc('evm_setNextBlockTimestamp', [when])
    observed = dict(req, payer=a['sender'], recipient=a['proxy'])
    def operation(): return [r.number(r.timelock, sig, a['operation']) for sig in ('isOperationReady(bytes32)', 'isOperationDone(bytes32)')]
    a.update(stateBefore=state(r, req, a), before=r.state_json(r.snapshot(observed)),
             operationBefore=operation(), observedAtBefore=now, walletNonceBefore=r.number(r.gov, 'nonce()'))
    receipt, _ = r.send(a['sender'], r.gov, execute, expected=error_data(a, r.abi) is None, label='delay-'+a['label'])
    tx = r.report['transactions'][-1]
    tx['trace'] = r.rpc('debug_traceTransaction', [receipt['transactionHash'], {'tracer':'callTracer'}])
    mined_at = int(r.rpc('eth_getBlockByNumber', [receipt['blockNumber'], False])['timestamp'], 16)
    a.update(transactionHash=receipt['transactionHash'], minedAt=mined_at,
             minedBlock=r.rpc('eth_getBlockByNumber', [receipt['blockNumber'], False]),
             operationAfter=operation(),
             stateAfter=state(r, req, a), after=r.state_json(r.snapshot(observed)),
             walletNonceAfter=r.number(r.gov, 'nonce()'), nonceAfter=int(r.rpc('eth_getTransactionCount', [a['sender'], 'latest']), 16),
             executionActive=r.number(r.router, 'executionActive()'), assertions='failed')
    st = next(t for t in r.report['transactions'] if t['scenario'] == r.group and t['receipt']['transactionHash'] == a['scheduleHash'])
    r.report.setdefault('delayChecks', []).append(a)
    verify(a, tx, st, r.abi, r.hash)
    a['assertions'] = 'passed'; r.save()
    return a


def execute(r, case):
    kind, variant = case['delay'].split('-', 1)
    _, req, _ = r.prepare(case)
    delay = int(r.base_envs['GOVERNANCE_DELAY_SECONDS'])
    require(delay > 3, 'delay fixtures need time for wallet approvals')
    base = dict(scenario=r.group, kind=kind, variant=variant, configuredDelay=delay,
                proxy=r.router if kind=='router' else r.registry, timelock=r.timelock, wallet=r.gov,
                operator=r.operator, sender=r.gov_owners[0], newGuardian=r.other)
    if variant == 'boundary':
        a = dict(base, label='early'); plan = schedule(r, a)
        attempt(r, req, a, plan, exact=True)
        attempt(r, req, dict(base, label='ready'), plan, exact=True, renew=False)
    else:
        require(variant == 'floor', 'unknown delay variant')
        blocked = dict(base, label='floor-blocked'); plan = schedule(r, blocked)
        attempt(r, req, dict(base, label='lower'))
        attempt(r, req, blocked, plan)
        attempt(r, req, dict(base, label='raise'))
        attempt(r, req, dict(base, label='floor-retry'), plan)
    # Production proxies remain tradeable after every governed delay action.
    recipe, req, route = r.prepare(case)
    r.swap(recipe, req, route)


def verify_inventory(report, cases, configured_delay):
    require(report['governanceProfile']['delaySeconds'] == configured_delay
            and int(report['releaseParameters']['GOVERNANCE_DELAY_SECONDS']) == configured_delay
            and set(report['governanceBinding'].values()) == {configured_delay}, 'delay YAML/deployment binding mismatch')
    records = report.get('delayChecks', [])
    count = 0
    for case in cases:
        if case['mutation'] != 'delay': continue
        kind, variant = case['delay'].split('-', 1)
        items = [a for a in records if a['scenario'] == case['id']]
        require([a['label'] for a in items] == LABELS[variant], 'delay evidence inventory mismatch')
        for a in items:
            require(a['kind'] == kind and a['variant'] == variant and a['configuredDelay'] == configured_delay,
                    'delay scenario/profile mismatch')
            require(a['timelock'] == report['deployment']['timelock']
                    and a['wallet'] == report['deployment']['governanceWallet'], 'delay deployment identity mismatch')
            require(a['proxy'] == report['deployment'][kind], 'delay proxy identity mismatch')
        first, retry = {'boundary': (0, 1), 'floor': (1, 3)}[variant]
        require(all(items[first][k] == items[retry][k] for k in ('operation', 'scheduleHash', 'outerData', 'proxy', 'salt')),
                'delay recovery did not retry original operation')
        if variant == 'boundary':
            require(items[0]['walletNonceAfter'] == items[1]['walletNonceBefore'], 'delay boundary wallet approval not preserved')
        count += len(items)
    require(count == len(records), 'unexpected delay evidence')


def faults():
    """Deliberate evidence faults, each with a specific expected rejection reason."""
    return [
        ('delay-one-second-early', 'delay-router-boundary', 'ready',
         lambda a,t,s: a.__setitem__('minedAt', a['minedAt']-1), 'timestamp binding'),
        ('delay-wrong-schedule', 'delay-router-boundary', 'ready',
         lambda a,t,s: s['transaction'].__setitem__('input', '0x'), 'schedule binding'),
        ('delay-operation-not-complete', 'delay-registry-boundary', 'ready',
         lambda a,t,s: a.__setitem__('operationAfter', [1,0]), 'operation status'),
        ('delay-early-role-change', 'delay-router-boundary', 'early',
         lambda a,t,s: a['stateAfter']['prefix'].__setitem__(2, word(0)), 'preserved state'),
        ('delay-floor-silently-lowered', 'delay-registry-floor', 'floor-blocked',
         lambda a,t,s: a['stateAfter']['prefix'].__setitem__(4, word(a['configuredDelay']-1)), 'preserved state'),
        ('delay-raised-not-exercised', 'delay-router-floor', 'floor-retry',
         lambda a,t,s: a['stateBefore'].__setitem__('liveDelay', a['configuredDelay']), 'raised floor'),
        ('delay-wrong-floor-error', 'delay-router-floor', 'floor-blocked',
         lambda a,t,s: t['trace'].__setitem__('output','0x12345678'), 'exact revert'),
        ('delay-floor-fund-leak', 'delay-registry-floor', 'floor-retry',
         lambda a,t,s: a['after']['nativeBalances'].__setitem__(a['sender'], a['before']['nativeBalances'][a['sender']]), 'observed funds'),
    ]
