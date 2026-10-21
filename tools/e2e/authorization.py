"""Authorization rejection evidence, including observed business and governance state."""
import copy

LABELS = {
 'operator-boundary': ['operator-pause', 'operator-roles', 'operator-engine', 'operator-fee', 'operator-register', 'operator-upgrade'],
 'guardian-separation': ['router-guardian-registry-disable', 'registry-guardian-router-pause'],
 'governance-wallet-boundary': ['wallet-direct-roles', 'wallet-direct-register'],
 'router-outsider': ['pause', 'resume', 'roles', 'engine', 'register-fee', 'current-fee', 'disable-fee', 'enable-fee'],
 'registry-outsider': ['disable-adapter', 'enable-adapter', 'register-adapter', 'registry-guardian', 'registry-upgrade'],
 'guardian-one-way': ['guardian-resume', 'guardian-enable-fee', 'guardian-enable-adapter'],
 'role-rotation': ['old-guardian-pause', 'old-operator-resume', 'old-registry-guardian-disable'],
}


def require(condition, message):
    if not condition: raise RuntimeError(message)


def verify(record, tx, unauthorized):
    receipt, mined = tx['receipt'], tx['transaction']
    intent = record['intent']
    require(int(receipt['status'], 16) == 0, 'authorization rejection did not revert')
    require(record['transactionHash'] == receipt['transactionHash'] == mined['hash']
            and tx['canonicalBlockHash'] == receipt['blockHash'] == mined['blockHash']
            and receipt['blockNumber'] == mined['blockNumber']
            and receipt['transactionIndex'] == mined['transactionIndex'], 'authorization receipt identity mismatch')
    require(mined['from'].lower() == intent['sender'] and mined['to'].lower() == intent['target']
            and mined['input'] == intent['data'] and int(mined['value'], 16) == 0
            and int(mined['chainId'], 16) == 5000 and int(mined['gas'], 16) == 29000000,
            'authorization transaction intent mismatch')
    require(record['nonceAfter'] == int(mined['nonce'], 16) + 1, 'authorization nonce mismatch')
    require(tx.get('trace', {}).get('output') == unauthorized, 'authorization exact revert mismatch')
    require(not receipt['logs'], 'authorization failure retained logs')
    require(record['controlBefore'] == record['controlAfter'], 'authorization governance state changed')
    expected = copy.deepcopy(record['before'])
    sender = intent['sender']
    expected['nativeBalances'][sender] = str(int(expected['nativeBalances'][sender]) -
                                          int(receipt['gasUsed'], 16) * int(receipt['effectiveGasPrice'], 16))
    require(expected == record['after'], 'authorization business state did not roll back')
    require(record['executionActive'] == 0, 'authorization left execution active')


IMPLEMENTATION_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc'


def controls(r, req, wallets):
    queries = [(r.router, sig, ()) for sig in ('governance()', 'operator()', 'guardian()', 'paused()', 'engine()', 'executionVersion()', 'MIN_GOVERNANCE_DELAY()')]
    queries += [(r.router, 'currentFeePolicy(uint8)', (1,)), (r.router, 'getFeePolicy(bytes32)', (req['feePolicyHash'],))]
    queries += [(r.registry, sig, ()) for sig in ('governance()', 'guardian()', 'adapterCount()', 'MIN_GOVERNANCE_DELAY()')]
    queries += [(r.registry, 'getAdapter(uint16)', (a['id'],)) for a in r.adapters.values()]
    queries += [(wallet, 'nonce()', ()) for wallet in wallets]
    state = {target + ':' + signature + ':' + str(args): r.view(target, signature, *args)
             for target, signature, args in queries}
    for target in (r.router, r.registry):
        state[target + ':implementation'] = r.rpc('eth_getStorageAt', [target, IMPLEMENTATION_SLOT, 'latest'])
    return state


def rejected(r, req, label, sender, target, data, wallets):
    observed_request = dict(req, payer=sender, recipient=target)
    before = r.state_json(r.snapshot(observed_request))
    control_before = controls(r, req, wallets)
    receipt, _ = r.send(sender, target, data, expected=False, label='auth-' + label)
    tx = r.report['transactions'][-1]
    record = {'scenario': r.group, 'label': label, 'transactionHash': receipt['transactionHash'],
              'intent': {'sender': sender, 'target': target, 'data': data}, 'before': before,
              'after': r.state_json(r.snapshot(observed_request)), 'controlBefore': control_before,
              'controlAfter': controls(r, req, wallets),
              'nonceAfter': int(r.rpc('eth_getTransactionCount', [sender, 'latest']), 16),
              'executionActive': r.number(r.router, 'executionActive()'), 'assertions': 'failed'}
    r.report.setdefault('authorizationChecks', []).append(record)
    verify(record, tx, r.abi('Unauthorized()'))
    record['assertions'] = 'passed'
    r.save()


def execute(r, case):
    from routes import address, words
    _, req, _ = r.prepare(case)
    wallets = [r.gov, r.operator]
    kind = case['authorization']
    def reject(label, sender, target, signature, *args):
        rejected(r, req, label, sender, target, r.abi(signature, *args), wallets)
    def paused(value): require(r.number(r.router, 'paused()') == int(value), 'authorized pause transition missing')
    def enabled(value): require(words(r.view(r.registry, 'getAdapter(uint16)', 1))[4] == int(value), 'authorized adapter transition missing')
    def resume(wallet=r.operator):
        r.wallet(wallet, r.op_owners, r.router, r.abi('setPaused(bool)', 'false'), 'authorized-resume')
        paused(False)
    if kind in ('operator-boundary', 'governance-wallet-boundary'):
        wallet, owners = (r.operator, r.op_owners) if kind == 'operator-boundary' else (r.gov, r.gov_owners)
        a = r.adapters['moeClassic']
        impl = address(int(r.rpc('eth_getStorageAt', [r.router, IMPLEMENTATION_SLOT, 'latest']), 16))
        register = r.abi('registerAdapter(address,address,uint8,uint32,bytes32)',
                         a['executor'], a['quoter'], 1, 100000, r.hash('0x5678'))
        if kind == 'operator-boundary':
            calls = [('operator-pause', r.router, r.abi('setPaused(bool)', 'true')),
                     ('operator-roles', r.router, r.abi('setRoles(address,address)', r.operator, r.other)),
                     ('operator-engine', r.router, r.abi('setEngine(address)', r.engine)),
                     ('operator-fee', r.router, r.abi('setCurrentFeePolicy(uint8,bytes32)', 1, req['feePolicyHash'])),
                     ('operator-register', r.registry, register),
                     ('operator-upgrade', r.router, r.abi('upgradeToAndCall(address,bytes)', impl, '0x'))]
        else:
            calls = [('wallet-direct-roles', r.router, r.abi('setRoles(address,address)', r.operator, r.other)),
                     ('wallet-direct-register', r.registry, register)]
        for label, target, data in calls:
            for owner in owners:
                r.send(owner, wallet, r.abi('approve(address,bytes)', target, data), label=label+'-approve')
            reject(label, owners[0], wallet, 'execute(address,bytes)', target, data)
        r.send(r.guardian, r.router, r.abi('setPaused(bool)', 'true'), label='authorized-pause'); paused(True)
        resume()
        if kind == 'governance-wallet-boundary':
            r.governance(r.router, r.abi('setRoles(address,address)', r.operator, r.other), 'timelock-roles')
            require(address(r.number(r.router, 'guardian()')) == r.other, 'timelock role change missing')
    elif kind == 'guardian-separation':
        reject('router-guardian-registry-disable', r.guardian, r.registry, 'disableAdapter(uint16)', 1)
        reject('registry-guardian-router-pause', r.registry_guardian, r.router, 'setPaused(bool)', 'true')
        r.send(r.registry_guardian, r.registry, r.abi('disableAdapter(uint16)', 1), label='proper-registry-guardian'); enabled(False)
        r.governance(r.registry, r.abi('enableAdapter(uint16)', 1), 'restore-cross-role-adapter'); enabled(True)
        r.send(r.guardian, r.router, r.abi('setPaused(bool)', 'true'), label='proper-router-guardian'); paused(True)
        resume()
    elif kind == 'router-outsider':
        calls = [('pause', 'setPaused(bool)', ('true',)), ('resume', 'setPaused(bool)', ('false',)),
                 ('roles', 'setRoles(address,address)', (r.operator, r.other)),
                 ('engine', 'setEngine(address)', (r.engine,)),
                 ('register-fee', 'registerFeePolicy((uint8,uint16,address))', ('(1,25,' + r.treasury + ')',)),
                 ('current-fee', 'setCurrentFeePolicy(uint8,bytes32)', (1, req['feePolicyHash'])),
                 ('disable-fee', 'setFeePolicyEnabled(bytes32,bool)', (req['feePolicyHash'], 'false')),
                 ('enable-fee', 'setFeePolicyEnabled(bytes32,bool)', (req['feePolicyHash'], 'true'))]
        for label, signature, args in calls: reject(label, r.user, r.router, signature, *args)
        r.send(r.guardian, r.router, r.abi('setPaused(bool)', 'true'), label='authorized-pause'); paused(True)
        resume()
        r.fee_change(25)
    elif kind == 'registry-outsider':
        a = r.adapters['moeClassic']
        impl = address(int(r.rpc('eth_getStorageAt', [r.registry, IMPLEMENTATION_SLOT, 'latest']), 16))
        calls = [('disable-adapter', 'disableAdapter(uint16)', (1,)), ('enable-adapter', 'enableAdapter(uint16)', (1,)),
                 ('register-adapter', 'registerAdapter(address,address,uint8,uint32,bytes32)',
                  (a['executor'], a['quoter'], 1, 100000, r.hash('0x1234'))),
                 ('registry-guardian', 'setGuardian(address)', (r.other,)),
                 ('registry-upgrade', 'upgradeToAndCall(address,bytes)', (impl, '0x'))]
        for label, signature, args in calls: reject(label, r.user, r.registry, signature, *args)
        r.send(r.registry_guardian, r.registry, r.abi('disableAdapter(uint16)', 1), label='authorized-disable'); enabled(False)
        r.governance(r.registry, r.abi('enableAdapter(uint16)', 1), 'authorized-restore'); enabled(True)
    elif kind == 'guardian-one-way':
        r.send(r.guardian, r.router, r.abi('setPaused(bool)', 'true'), label='guardian-pause'); paused(True)
        reject('guardian-resume', r.guardian, r.router, 'setPaused(bool)', 'false')
        resume()
        r.send(r.guardian, r.router, r.abi('setFeePolicyEnabled(bytes32,bool)', req['feePolicyHash'], 'false'), label='guardian-disable-fee')
        require(words(r.view(r.router, 'getFeePolicy(bytes32)', req['feePolicyHash']))[-1] == 0, 'guardian fee disable missing')
        reject('guardian-enable-fee', r.guardian, r.router, 'setFeePolicyEnabled(bytes32,bool)', req['feePolicyHash'], 'true')
        r.governance(r.router, r.abi('setFeePolicyEnabled(bytes32,bool)', req['feePolicyHash'], 'true'), 'governance-restore-fee')
        require(words(r.view(r.router, 'getFeePolicy(bytes32)', req['feePolicyHash']))[-1] == 1, 'governance fee restore missing')
        r.send(r.registry_guardian, r.registry, r.abi('disableAdapter(uint16)', 1), label='guardian-disable-adapter'); enabled(False)
        reject('guardian-enable-adapter', r.registry_guardian, r.registry, 'enableAdapter(uint16)', 1)
        r.governance(r.registry, r.abi('enableAdapter(uint16)', 1), 'governance-restore-adapter'); enabled(True)
    elif kind == 'role-rotation':
        new_operator = r.create('RoleWallet.sol', 'E2ERoleWallet', 'constructor(address,address)', *r.op_owners)
        wallets.append(new_operator)
        r.governance(r.router, r.abi('setRoles(address,address)', new_operator, r.other), 'rotate-router-roles')
        require(address(r.number(r.router, 'operator()')) == new_operator and address(r.number(r.router, 'guardian()')) == r.other,
                'router role rotation missing')
        reject('old-guardian-pause', r.guardian, r.router, 'setPaused(bool)', 'true')
        r.send(r.other, r.router, r.abi('setPaused(bool)', 'true'), label='new-guardian-pause'); paused(True)
        data = r.abi('setPaused(bool)', 'false')
        for owner in r.op_owners:
            r.send(owner, r.operator, r.abi('approve(address,bytes)', r.router, data), label='old-operator-approve')
        reject('old-operator-resume', r.op_owners[0], r.operator, 'execute(address,bytes)', r.router, data)
        resume(new_operator)
        r.governance(r.registry, r.abi('setGuardian(address)', r.other), 'rotate-registry-guardian')
        require(address(r.number(r.registry, 'guardian()')) == r.other, 'registry guardian rotation missing')
        reject('old-registry-guardian-disable', r.registry_guardian, r.registry, 'disableAdapter(uint16)', 1)
        r.send(r.other, r.registry, r.abi('disableAdapter(uint16)', 1), label='new-registry-guardian-disable'); enabled(False)
        r.governance(r.registry, r.abi('enableAdapter(uint16)', 1), 'restore-after-rotation'); enabled(True)
    else: raise ValueError('unknown authorization scenario')
    actual = [x['label'] for x in r.report['authorizationChecks'] if x['scenario'] == r.group]
    require(actual == LABELS[kind], 'authorization rejection inventory mismatch')
    recipe, request, route = r.prepare(case)
    r.swap(recipe, request, route)
