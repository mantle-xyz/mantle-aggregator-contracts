"""Mined UUPS lifecycle evidence using compatible, explicitly test-only extensions."""
import copy
from authorization import controls, IMPLEMENTATION_SLOT
from routes import address, words
from jit import flatten

KINDS = ('router', 'registry', 'router-init-revert', 'registry-init-revert', 'router-requires-pause')
INITIALIZABLE = '0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00'
ROUTER_PACKED = hex(int('8840769f620a79ea06f4d2b6977e1b1efeb00fd6d965b9a188c36b42f0275300', 16) + 2)
ZERO = '0x' + '00'*32


def require(value, message):
    if not value: raise RuntimeError(message)


def word(value): return '0x' + int(value).to_bytes(32, 'big').hex()


def verify(record, tx, abi, keccak):
    receipt, mined = tx['receipt'], tx['transaction']
    success = record['error'] is None
    require(int(receipt['status'], 16) == int(success), 'upgrade transaction status mismatch')
    require(receipt['transactionHash'] == mined['hash'] == record['transactionHash']
            and tx['canonicalBlockHash'] == receipt['blockHash'] == mined['blockHash']
            and receipt['blockNumber'] == mined['blockNumber'] and receipt['transactionIndex'] == mined['transactionIndex'],
            'upgrade receipt identity mismatch')
    require(mined['from'].lower() == record['sender'] and mined['to'].lower() == record['wallet']
            and mined['input'] == record['outerData'] and int(mined['value'], 16) == 0
            and int(mined['chainId'], 16) == 5000 and int(mined['gas'], 16) == 29000000
            and record['nonceAfter'] == int(mined['nonce'],16) + 1, 'upgrade transaction identity mismatch')
    proxy, implementation = record['proxy'], record['implementation']
    init = abi('initializeV2(uint256,bool)', 42, 'true' if record['error'] == 'E2EInitializationRejected()' else 'false')
    payload = abi('upgradeToAndCall(address,bytes)', implementation, init)
    execute = abi('execute(address,uint256,bytes,bytes32,bytes32)', proxy, 0, payload, ZERO, record['salt'])
    require(record['outerData'] == abi('execute(address,bytes)', record['timelock'], execute), 'upgrade calldata binding mismatch')
    calls = list(flatten(tx.get('trace', {})))
    require(any(n.get('type') == 'CALL' and n.get('to','').lower() == record['timelock'] and n.get('input') == execute for n in calls)
            and any(n.get('type') == 'CALL' and n.get('to','').lower() == proxy and n.get('input') == payload for n in calls),
            'upgrade governed call chain missing')
    initializers = [n for n in calls if n.get('type') == 'DELEGATECALL' and n.get('to','').lower() == implementation and n.get('input') == init]
    require(len(initializers) == int(record['error'] != 'UpgradeRequiresPause()'), 'upgrade initializer call witness missing')
    if initializers:
        require(bool(initializers[0].get('error')) == (not success), 'upgrade initializer outcome mismatch')
    before, after = record['controlBefore'], record['controlAfter']
    expected = copy.deepcopy(before)
    if success:
        require(before[proxy+':implementation'] != word(int(implementation,16)), 'upgrade did not replace implementation')
        expected[proxy+':implementation'] = word(int(implementation,16))
        expected['extension'] = word(42)
        expected['initialized'] = word(2)
        if record['kind'] == 'router':
            key = record['router'] + ':executionVersion():()'
            require(after[key] != before[key] and after[key] != ZERO, 'router upgrade did not invalidate version')
            expected[key] = after[key]
            expected['routerPacked'] = word(int(before['routerPacked'],16) + (1 << 160))
        require(record['marker'] == 2, 'upgraded proxy did not execute V2 code')
        logs = [l for l in receipt['logs'] if l['address'].lower() == proxy and l['topics']
                and l['topics'][0] == keccak('Upgraded(address)')]
        require(len(logs) == 1 and logs[0]['topics'][1] == word(int(implementation,16)), 'upgrade event missing or wrong implementation')
        initialized = [l for l in receipt['logs'] if l['address'].lower() == proxy and l['topics']
                       and l['topics'][0] == keccak('Initialized(uint64)')]
        require(len(initialized) == 1 and words(initialized[0]['data']) == [2], 'upgrade initialization event missing')
    else:
        require(tx.get('trace', {}).get('output') == abi(record['error']), 'upgrade exact revert mismatch')
        require(not receipt['logs'], 'failed upgrade retained logs')
    require(expected == after, 'upgrade preserved state mismatch')
    require(record['operationBefore'] == [1,0] and record['operationAfter'] == ([0,1] if success else [1,0]),
            'upgrade timelock operation state mismatch')
    require(record['walletNonceAfter'] == record['walletNonceBefore'] + int(success), 'upgrade wallet nonce mismatch')
    balances = copy.deepcopy(record['before'])
    sender = record['sender']
    balances['nativeBalances'][sender] = str(int(balances['nativeBalances'][sender]) -
        int(receipt['gasUsed'],16)*int(receipt['effectiveGasPrice'],16))
    require(balances == record['after'], 'upgrade changed observed funds or allowances')
    require(record['executionActive'] == 0, 'upgrade left execution active')


def state(r, req, proxy, extension, old_policy):
    result = controls(r, req, [])
    result['extension'] = r.rpc('eth_getStorageAt', [proxy, extension, 'latest'])
    result['initialized'] = r.rpc('eth_getStorageAt', [proxy, INITIALIZABLE, 'latest'])
    result['routerPacked'] = r.rpc('eth_getStorageAt', [r.router, ROUTER_PACKED, 'latest'])
    result['historicalFee'] = r.view(r.router, 'getFeePolicy(bytes32)', old_policy)
    result['wrappedNative'] = r.view(r.router, 'wrappedNative()')
    result['registryBinding'] = r.view(r.router, 'registry()')
    result['proxyCode'] = r.hash(r.rpc('eth_getCode', [proxy,'latest']))
    return result


def schedule(r, proxy, implementation, reject, label):
    init = r.abi('initializeV2(uint256,bool)', 42, 'true' if reject else 'false')
    payload = r.abi('upgradeToAndCall(address,bytes)', implementation, init)
    salt = r.hash('0x' + (r.group + ':' + label).encode().hex())
    args = (proxy, 0, payload, ZERO, salt)
    r.wallet(r.gov, r.gov_owners, r.timelock, r.abi('schedule(address,uint256,bytes,bytes32,bytes32,uint256)', *args, int(r.base_envs['GOVERNANCE_DELAY_SECONDS'])), label+'-schedule')
    r.rpc('evm_increaseTime', [int(r.base_envs['GOVERNANCE_DELAY_SECONDS']) + 1]); r.rpc('evm_mine')
    execute = r.abi('execute(address,uint256,bytes,bytes32,bytes32)', *args)
    for owner in r.gov_owners:
        r.send(owner, r.gov, r.abi('approve(address,bytes)', r.timelock, execute), label=label+'-approve')
    return {'salt': salt, 'operation': r.view(r.timelock, 'hashOperation(address,uint256,bytes,bytes32,bytes32)', *args),
            'outerData': r.abi('execute(address,bytes)', r.timelock, execute)}


def attempt(r, req, proxy, implementation, kind, extension, old_policy, plan, error=None):
    sender = r.gov_owners[0]
    observed = dict(req, payer=sender, recipient=proxy)
    def operation(): return [r.number(r.timelock, s, plan['operation']) for s in ('isOperationReady(bytes32)', 'isOperationDone(bytes32)')]
    record = dict(plan, scenario=r.group, kind=kind, proxy=proxy, implementation=implementation, router=r.router,
                  sender=sender, wallet=r.gov, timelock=r.timelock, error=error,
                  before=r.state_json(r.snapshot(observed)), controlBefore=state(r,req,proxy,extension,old_policy),
                  operationBefore=operation(), walletNonceBefore=r.number(r.gov,'nonce()'))
    receipt, trace = r.send(sender, r.gov, plan['outerData'], expected=error is None, label='upgrade-execute')
    if error is None:
        trace = r.rpc('debug_traceTransaction', [receipt['transactionHash'], {'tracer':'callTracer'}])
        r.report['transactions'][-1]['trace'] = trace
    record.update(transactionHash=receipt['transactionHash'], after=r.state_json(r.snapshot(observed)),
                  controlAfter=state(r,req,proxy,extension,old_policy), operationAfter=operation(),
                  walletNonceAfter=r.number(r.gov,'nonce()'), marker=r.number(proxy,'e2eVersion()') if error is None else None,
                  nonceAfter=int(r.rpc('eth_getTransactionCount',[sender,'latest']),16),
                  executionActive=r.number(r.router,'executionActive()'), assertions='failed')
    r.report.setdefault('upgradeChecks',[]).append(record)
    verify(record,r.report['transactions'][-1],r.abi,r.hash)
    record['assertions']='passed';r.save()


def execute(r, case):
    spec = case['upgrade']; kind = 'router' if spec.startswith('router') else 'registry'
    proxy = r.router if kind == 'router' else r.registry
    old_policy = r.view(r.router,'currentFeePolicy(uint8)',1)
    r.fee_change(25)
    r.send(r.registry_guardian,r.registry,r.abi('disableAdapter(uint16)',5),label='preserve-disabled-entry')
    recipe, req, route = r.prepare(case)
    implementation = r.create('UpgradeTargets.sol','E2ERouterV2' if kind=='router' else 'E2ERegistryV2','constructor()')
    extension = r.hash('0x'+('e2e.'+kind+'.v2.extension').encode().hex())
    def pause():
        r.send(r.guardian,r.router,r.abi('setPaused(bool)','true'),label='pause-for-upgrade')
        require(r.number(r.router,'paused()')==1,'upgrade pause missing')
    if kind=='router' and spec != 'router-requires-pause': pause()
    plan = schedule(r,proxy,implementation,spec.endswith('init-revert'),'upgrade')
    if spec.endswith('init-revert'):
        attempt(r,req,proxy,implementation,kind,extension,old_policy,plan,'E2EInitializationRejected()')
        plan = schedule(r,proxy,implementation,False,'recovery-upgrade')
    elif spec=='router-requires-pause':
        attempt(r,req,proxy,implementation,kind,extension,old_policy,plan,'UpgradeRequiresPause()')
        pause()  # Same matured operation and unchanged wallet approval recover without rescheduling.
    attempt(r,req,proxy,implementation,kind,extension,old_policy,plan)
    if kind=='router':
        r.wallet(r.operator,r.op_owners,r.router,r.abi('setPaused(bool)','false'),'resume-upgraded-router')
        current = r.view(r.router,'executionVersion()')
        r.swap(recipe,req,route,'ExecutionVersionMismatch(bytes32,bytes32)',[req['executionVersion'],current])
        recipe,req,route = r.prepare(case)
    else:
        require(r.view(r.router,'executionVersion()') == req['executionVersion'], 'registry-only upgrade changed prepared version')
    r.swap(recipe,req,route,expectations={'feeBps':25,'feeCondition':'positive'})
