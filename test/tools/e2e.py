#!/usr/bin/env python3
"""Offline checks for the RPC E2E runner's codec, accounting and local-node guard."""
import copy
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/e2e'))
import routes
import runner
import effectiveness
import jit
import resources
import quote_gas
import malformed
import authorization
import upgrades
import delay
import safe


class E2ETest(unittest.TestCase):
    def test_replay_engine_binding_does_not_apply_future_deployment_to_earlier_swap(self):
        report={'deployment':{'engine':'old'},'transactions':[
            {'scenario':'safe','label':'deploy-RouterEngine','receipt':{'blockNumber':'0xa','transactionIndex':'0x1','contractAddress':'NEW'}},
            {'scenario':'other','label':'deploy-RouterEngine','receipt':{'blockNumber':'0x1','transactionIndex':'0x0','contractAddress':'WRONG'}}]}
        for block,index,expected in [('0x9','0x0','old'),('0xa','0x0','old'),('0xa','0x2','new'),('0xb','0x0','new')]:
            self.assertEqual(effectiveness.engine_at(report,'safe',{'blockNumber':block,'transactionIndex':index}),expected)

    def test_safe_inventory_rejects_missing_environment_and_orphan_records(self):
        case=next(c for c in self.config['scenarios'] if c['mutation']=='safe')
        with self.assertRaisesRegex(RuntimeError,'environment inventory'):
            safe.verify_inventory({},[case],{},None,None)
        with self.assertRaisesRegex(RuntimeError,'unexpected Safe evidence'):
            safe.verify_inventory({'safeChecks':[{}]},[],{},None,None)

    def test_safe_official_artifacts_match_published_runtime(self):
        artifacts=safe.fixtures(ROOT,lambda data:effectiveness.cast('keccak',data))
        self.assertEqual(set(artifacts),{'SafeL2','SafeProxy','SafeProxyFactory'})
        for name in ('ExecutionSuccess','ExecutionFailure'):
            event=next(x for x in artifacts['SafeL2']['abi'] if x.get('name')==name)
            self.assertTrue(event['inputs'][0]['indexed'])

    def test_safe_eip712_digest_and_signature_are_bound_to_chain_wallet_nonce_and_data(self):
        abi=lambda sig,*args:effectiveness.cast('calldata',sig,*map(str,args))
        keccak=lambda data:effectiveness.cast('keccak',data)
        tx=dict(to='0x'+'22'*20,value=0,data='0x1234',operation=0,safeTxGas=0,baseGas=0,gasPrice=0,
                gasToken=safe.ZERO_ADDRESS,refundReceiver=safe.ZERO_ADDRESS,nonce=3)
        typed=safe.typed_data('0x'+'11'*20,tx)
        import subprocess
        signature=subprocess.check_output(['cast','wallet','sign','--data',json.dumps(typed),'--mnemonic',runner.MNEMONIC,'--mnemonic-index','1'],text=True,env=runner.clean_env()).strip()
        owner='0x70997970c51812dc3a010c7d01b50e0d17dc79c8'
        safe.verify_signature(owner,safe.digest(typed,abi,keccak),signature)
        for section,key,value in [('domain','chainId',5003),('domain','verifyingContract','0x'+'33'*20),('message','nonce',4),('message','data','0x1235')]:
            changed=copy.deepcopy(typed);changed[section][key]=value
            with self.subTest(key=key),self.assertRaises(RuntimeError):safe.verify_signature(owner,safe.digest(changed,abi,keccak),signature)

    def safe_record_fixture(self, mode='success'):
        abi=lambda sig,*args:effectiveness.cast('calldata',sig,*map(str,args))
        keccak=lambda data:effectiveness.cast('keccak',data)
        relayer,wallet,operator,router,registry,timelock,singleton,owner,owner2=['0x'+format(i,'040x') for i in range(1,10)]
        packed=lambda x:'0x'+''.join(upgrades.word(i)[2:] for i in x)
        env=dict(governance=wallet,operator=operator,governanceOwners=[owner,owner2],operatorOwners=[owner,owner2],
                 threshold=2,singleton=singleton,proxyCodeHash='code')
        config=dict(owners=packed([32,2,int(owner,16),int(owner2,16)]),threshold=2,singleton=upgrades.word(int(singleton,16)),nonce=0,codeHash='code')
        before={'safeGovernance':copy.deepcopy(config),'safeOperator':copy.deepcopy(config),router+':paused():()':upgrades.word(1)}
        label='operator-resume';wallet_kind='operator';target=router;data=abi('setPaused(bool)','false');plan=None;phase=None;action='resume';error=None
        if mode=='reverted':label='insufficient';action='none';error=abi('Error(string)','GS020')
        if mode=='inner-failure':
            label='inner-failure';wallet_kind='governance';target=timelock;action='roles';phase='execute'
            inner=abi('setRoles(address,address)',operator,owner);args=(router,0,inner,upgrades.ZERO,upgrades.ZERO)
            plan=dict(target=router,data=inner,salt=upgrades.ZERO,delay=60,action='roles',effect={'guardian':owner},
                      operation=keccak('0x'+abi('f(address,uint256,bytes,bytes32,bytes32)',*args)[10:]))
            data=abi('execute(address,uint256,bytes,bytes32,bytes32)',*args);before['operationTimestamp']=160
            error=abi('TimelockUnexpectedOperationState(bytes32,bytes32)',plan['operation'],upgrades.word(4))
        chosen=env[wallet_kind]
        stx=dict(to=target,value=0,data=data,operation=0,safeTxGas=1000000 if mode=='inner-failure' else 0,
                 baseGas=0,gasPrice=0,gasToken=safe.ZERO_ADDRESS,refundReceiver=safe.ZERO_ADDRESS,nonce=0)
        entries=[dict(signer=o,signature='0x'+'11'*64+'1b') for o in [owner,owner2][:1 if mode=='reverted' else 2]]
        typed=safe.typed_data(chosen,stx);hash_=safe.digest(typed,abi,keccak)
        outer=abi(safe.EXEC,*safe.tx_values(stx),'0x'+''.join(x['signature'][2:] for x in entries))
        after=copy.deepcopy(before)
        if mode!='reverted':after['safeGovernance' if wallet_kind=='governance' else 'safeOperator']['nonce']=1
        if mode=='success':after[router+':paused():()']=upgrades.word(0)
        h='0x'+'ab'*32
        a=dict(label=label,outcome=mode,error=error,transactionHash=h,environment=env,wallet=chosen,walletKind=wallet_kind,
               relayer=relayer,router=router,registry=registry,timelock=timelock,treasury=owner,safeTx=stx,safeHash=hash_,
               typedData=typed,signatures=entries,outerData=outer,action=action,plan=plan,phase=phase,
               nonceAfter=4,controlBefore=before,controlAfter=after,before={'nativeBalances':{relayer:'100'}},
               after={'nativeBalances':{relayer:'80'}},executionActive=0,
               block=dict(hash=h,number='0x1',timestamp=hex(159),transactions=[h]))
        calls=[dict(type='DELEGATECALL',to=singleton,input=outer)]
        if mode!='reverted':calls.append(dict(type='CALL',to=target,input=data,**({'error':'reverted','output':error} if mode=='inner-failure' else {})))
        logs=[] if mode=='reverted' else [dict(address=chosen,topics=[keccak('ExecutionSuccess(bytes32,uint256)' if mode=='success' else 'ExecutionFailure(bytes32,uint256)'),hash_],data=upgrades.word(0))]
        tx=dict(canonicalBlockHash=h,trace=dict(calls=calls,output=error if mode=='reverted' else upgrades.word(int(mode=='success'))),
                receipt=dict(status=hex(int(mode!='reverted')),transactionHash=h,blockHash=h,blockNumber='0x1',transactionIndex='0x0',logs=logs,gasUsed='0xa',effectiveGasPrice='0x2'),
                transaction=dict(hash=h,blockHash=h,blockNumber='0x1',transactionIndex='0x0',to=chosen,input=outer,value='0x0',chainId=hex(5000),gas=hex(29000000),nonce='0x3',**{'from':relayer}))
        return a,tx,abi,keccak,lambda *_:None

    def test_safe_oracle_distinguishes_outer_revert_inner_failure_and_success(self):
        for mode in ('success','reverted','inner-failure'):
            with self.subTest(mode=mode):safe.verify(*self.safe_record_fixture(mode))

    def test_safe_oracle_rejects_success_only_receipts_wrong_nonce_and_state_leaks(self):
        for defect in ('event','nonce','state','funds','return'):
            a,t,abi,keccak,verify=self.safe_record_fixture('inner-failure')
            if defect=='event':t['receipt']['logs'][0]['topics'][0]=keccak('ExecutionSuccess(bytes32,uint256)')
            elif defect=='nonce':a['controlAfter']['safeGovernance']['nonce']=0
            elif defect=='state':a['controlAfter']['operationTimestamp']=1
            elif defect=='funds':a['after']['nativeBalances'][a['relayer']]='100'
            else:t['trace']['output']=upgrades.word(1)
            with self.subTest(defect=defect),self.assertRaises(RuntimeError):safe.verify(a,t,abi,keccak,verify)

    def test_safe_catalog_rejects_unknown_kinds_and_native_flags(self):
        original=next(c for c in self.config['scenarios'] if c['mutation']=='safe')
        for change in [{'safe':'unknown'},{'nativeIn':True},{'nativeOut':True},{'mutation':None}]:
            config=copy.deepcopy(self.config);config['scenarios']=[dict(original,**change)]
            with self.assertRaises(RuntimeError):runner.validate_scenarios(config,None)

    def delay_fixture(self, label='ready', kind='router', variant='boundary'):
        abi = lambda sig,*args: effectiveness.cast('calldata', sig, *map(str,args))
        keccak = lambda data: effectiveness.cast('keccak', data)
        sender,wallet,timelock,proxy,operator,new,implementation,old = ['0x'+format(i,'040x') for i in range(1,9)]
        h,sh = '0x'+'ab'*32, '0x'+'cd'*32
        a = dict(label=label, kind=kind, variant=variant, configuredDelay=60, sender=sender, wallet=wallet,
                 timelock=timelock, proxy=proxy, operator=operator, newGuardian=new, implementation=implementation,
                 salt=upgrades.ZERO, scheduledDelay=60, scheduledAt=100, readyAt=160, scheduleHash=sh,
                 minedAt=159 if label=='early' else 160, observedAtBefore=102, nonceAfter=4,
                 transactionHash=h, executionActive=0, walletNonceBefore=2)
        target = proxy
        data = delay.payload(a,abi)
        args = (target,0,data,upgrades.ZERO,a['salt'])
        a['operation'] = keccak('0x'+abi('f(address,uint256,bytes,bytes32,bytes32)',*args)[10:])
        execute = abi('execute(address,uint256,bytes,bytes32,bytes32)',*args)
        a['outerData'] = abi('execute(address,bytes)',timelock,execute)
        floor = 60
        prefix = [upgrades.word(int(timelock,16)), upgrades.word(int(operator,16)), upgrades.word(1<<160), upgrades.word(floor)]
        if kind=='registry': prefix=[prefix[0],upgrades.word(9),upgrades.word(7),upgrades.word(0),upgrades.word(floor)]
        before = dict(prefix=prefix, initialized=upgrades.word(1), implementation=upgrades.word(int(old,16)),
                      liveDelay=60, proxyCode='preserved', controls={proxy+':guardian():()':upgrades.word(9)})
        a['stateBefore']=before; a['stateAfter']=copy.deepcopy(before)
        success=label not in delay.INVALID and label!='early'
        if success:
            if label in delay.ROLE:
                index=2 if kind=='router' else 1
                a['stateAfter']['prefix'][index]=upgrades.word((int(prefix[index],16)>>160<<160)|int(new,16))
                a['stateAfter']['controls'][proxy+':guardian():()']=upgrades.word(int(new,16))
        a.update(operationBefore=[0,0],operationAfter=[0,1] if success else [int(label!='early'),0],
                 walletNonceAfter=2+int(success),before={'nativeBalances':{sender:'100'}},after={'nativeBalances':{sender:'80'}})
        calls=[{'type':'CALL','to':timelock,'input':execute}]
        if label!='early': calls.append({'type':'CALL','to':target,'input':data})
        logs=[]
        tx={'canonicalBlockHash':h,'trace':{'calls':calls,'output':delay.error_data(a,abi) or '0x'},
            'receipt':dict(status=hex(int(success)),transactionHash=h,blockHash=h,blockNumber='0x2',transactionIndex='0x0',
                           logs=logs,gasUsed='0xa',effectiveGasPrice='0x2'),
            'transaction':dict(hash=h,blockHash=h,blockNumber='0x2',transactionIndex='0x0',nonce='0x3',to=wallet,
                               input=a['outerData'],value='0x0',chainId=hex(5000),gas=hex(29000000),**{'from':sender})}
        schedule=abi('execute(address,bytes)',timelock,abi('schedule(address,uint256,bytes,bytes32,bytes32,uint256)',*args,60))
        st={'canonicalBlockHash':sh,'receipt':dict(status='0x1',transactionHash=sh,blockHash=sh,logs=[
            {'address':timelock,'topics':[keccak('CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)'),a['operation'],upgrades.word(0)],
             'data':'0x'+abi('f(address,uint256,bytes,bytes32,uint256)',target,0,data,upgrades.ZERO,60)[10:]}]),
            'transaction':dict(hash=sh,blockHash=sh,blockNumber='0x1',transactionIndex='0x0',to=wallet,input=schedule,**{'from':sender})}
        a['minedBlock']=dict(hash=h,number='0x2',timestamp=hex(a['minedAt']),transactions=[h])
        a['scheduleBlock']=dict(hash=sh,number='0x1',timestamp=hex(100),transactions=[sh])
        return a,tx,st,abi,keccak

    def test_delay_oracle_accepts_exact_boundaries(self):
        for kind in ('router','registry'):
            for label in delay.LABELS['boundary']:
                with self.subTest(kind=kind,label=label): delay.verify(*self.delay_fixture(label,kind,'boundary'))

    def test_delay_oracle_rejects_wrong_boundary_rollback_and_dispatch(self):
        for defect in ('timestamp','state','schedule','operation','dispatch'):
            a,t,s,abi,keccak=self.delay_fixture('ready','registry','boundary')
            if defect=='timestamp': a['minedAt']-=1
            elif defect=='state': a['stateAfter']['prefix'][2]=upgrades.word(0)
            elif defect=='schedule': s['transaction']['input']='0x'
            elif defect=='operation': a['operationAfter']=[1,0]
            else: t['trace']['calls'].pop()
            with self.subTest(defect=defect),self.assertRaises(RuntimeError): delay.verify(a,t,s,abi,keccak)

    def test_delay_catalog_requires_known_kind_and_erc20_recovery(self):
        original=next(c for c in self.config['scenarios'] if c['mutation']=='delay')
        for change in [{'delay':'unknown'},{'nativeIn':True},{'nativeOut':True},{'mutation':None}]:
            config=copy.deepcopy(self.config);config['scenarios']=[dict(original,**change)]
            with self.assertRaises(RuntimeError): runner.validate_scenarios(config,None)

    def test_delay_inventory_rejects_profile_disagreement_missing_and_extra_records(self):
        report={'governanceProfile':{'delaySeconds':60},'releaseParameters':{'GOVERNANCE_DELAY_SECONDS':'60'},
                'governanceBinding':{'configuredDelay':60,'routerFloor':60},'delayChecks':[]}
        with self.assertRaisesRegex(RuntimeError,'inventory'): delay.verify_inventory(report,self.config['scenarios'],60)
        with self.assertRaisesRegex(RuntimeError,'binding'): delay.verify_inventory(report,[],172800)
        report['delayChecks']=[{'scenario':'unexpected'}]
        with self.assertRaisesRegex(RuntimeError,'unexpected'): delay.verify_inventory(report,[],60)

    def upgrade_fixture(self, error=None):
        a = ['0x'+format(i,'040x') for i in range(1,7)]
        sender, wallet, timelock, proxy, implementation, old = a
        abi = lambda signature,*args: signature + repr(args)
        before = {proxy+':implementation':upgrades.word(int(old,16)), proxy+':executionVersion():()':upgrades.word(1),
                  'extension':upgrades.word(0),'initialized':upgrades.word(1),'routerPacked':upgrades.word(1 << 160),
                  'historicalFee':'preserved'}
        after = copy.deepcopy(before)
        if error is None:
            after.update({proxy+':implementation':upgrades.word(int(implementation,16)),
                          proxy+':executionVersion():()':upgrades.word(2),'extension':upgrades.word(42),
                          'initialized':upgrades.word(2),'routerPacked':upgrades.word(2 << 160)})
        init = abi('initializeV2(uint256,bool)',42,'true' if error == 'E2EInitializationRejected()' else 'false')
        payload = abi('upgradeToAndCall(address,bytes)',implementation,init)
        execute = abi('execute(address,uint256,bytes,bytes32,bytes32)',proxy,0,payload,upgrades.ZERO,upgrades.ZERO)
        outer = abi('execute(address,bytes)',timelock,execute)
        h='0x'+'ab'*32
        r={'error':error,'transactionHash':h,'sender':sender,'wallet':wallet,'timelock':timelock,'proxy':proxy,
           'implementation':implementation,'router':proxy,'kind':'router','salt':upgrades.ZERO,'outerData':outer,
           'nonceAfter':4,'controlBefore':before,'controlAfter':after,'marker':2 if error is None else None,
           'operationBefore':[1,0],'operationAfter':[0,1] if error is None else [1,0],
           'walletNonceBefore':2,'walletNonceAfter':2+int(error is None),'executionActive':0,
           'before':{'nativeBalances':{sender:'100'}},'after':{'nativeBalances':{sender:'80'}}}
        calls=[{'type':'CALL','to':timelock,'input':execute},{'type':'CALL','to':proxy,'input':payload}]
        if error != 'UpgradeRequiresPause()':
            calls.append({'type':'DELEGATECALL','to':implementation,'input':init,**({'error':'reverted'} if error else {})})
        logs=[] if error else [{'address':proxy,'topics':['Upgraded(address)',upgrades.word(int(implementation,16))],'data':'0x'},
                              {'address':proxy,'topics':['Initialized(uint64)'],'data':upgrades.word(2)}]
        t={'canonicalBlockHash':h,'trace':{'calls':calls,'output':abi(error) if error else '0x'},
           'receipt':{'status':hex(int(error is None)),'transactionHash':h,'blockHash':h,'blockNumber':'0x1',
                      'transactionIndex':'0x0','logs':logs,'gasUsed':'0xa','effectiveGasPrice':'0x2'},
           'transaction':{'hash':h,'blockHash':h,'blockNumber':'0x1','transactionIndex':'0x0','from':sender,
                          'to':wallet,'input':outer,'value':'0x0','chainId':hex(5000),'gas':hex(29000000),'nonce':'0x3'}}
        return r,t,abi

    def test_upgrade_oracle_accepts_success_and_both_atomic_failure_paths(self):
        for error in [None,'E2EInitializationRejected()','UpgradeRequiresPause()']:
            record,tx,abi=self.upgrade_fixture(error)
            upgrades.verify(record,tx,abi,lambda text:text)

    def test_upgrade_oracle_detects_lost_storage_missing_code_and_operation_state(self):
        for defect in ['storage','marker','version','operation','event','funds']:
            record,tx,abi=self.upgrade_fixture()
            if defect=='storage': record['controlAfter']['historicalFee']='lost'
            elif defect=='marker': record['marker']=1
            elif defect=='version': record['controlAfter'][record['router']+':executionVersion():()']=upgrades.word(1)
            elif defect=='operation': record['operationAfter']=[1,0]
            elif defect=='event': tx['receipt']['logs']=[]
            else: record['after']['nativeBalances'][record['sender']]='100'
            with self.subTest(defect=defect), self.assertRaises(RuntimeError):
                upgrades.verify(record,tx,abi,lambda text:text)

    def test_failed_upgrade_cannot_retain_initializer_write_or_consume_operation(self):
        for defect in ['storage','operation','nonce','wrong-error']:
            record,tx,abi=self.upgrade_fixture('E2EInitializationRejected()')
            if defect=='storage': record['controlAfter']['extension']=upgrades.word(42)
            elif defect=='operation': record['operationAfter']=[0,1]
            elif defect=='nonce': record['walletNonceAfter']+=1
            else: tx['trace']['output']='0x12345678'
            with self.assertRaises(RuntimeError): upgrades.verify(record,tx,abi,lambda text:text)

    def test_upgrade_catalog_requires_a_known_erc20_lifecycle(self):
        original=next(c for c in self.config['scenarios'] if c['mutation']=='upgrade')
        for change in [{'upgrade':'unknown'},{'nativeIn':True},{'mutation':None}]:
            config=copy.deepcopy(self.config);config['scenarios']=[dict(original,**change)]
            with self.assertRaises(RuntimeError):runner.validate_scenarios(config,None)

    def test_cast_uint_strings_match_live_error_arguments_without_changing_strings(self):
        self.assertEqual(effectiveness.normalize_revert_args('uint256,uint8', ['45', '2']), [45, 2])
        self.assertEqual(effectiveness.normalize_revert_args('string,bytes32', ['45', '0x'+'ab'*32]),
                         ['45', '0x'+'ab'*32])
        self.assertEqual(effectiveness.normalize_revert_args('', []), [])
        with self.assertRaisesRegex(RuntimeError, 'argument count'):
            effectiveness.normalize_revert_args('uint256', [])

    def test_route_corruption_exact_decoder_offsets_and_semantic_errors(self):
        expected = {'empty': ('MalformedRoute(uint256)', [0]), 'version-only': ('MalformedRoute(uint256)', [1]),
                    'version': ('UnsupportedFormat(uint8)', [2]), 'token-index': ('MalformedRoute(uint256)', [45]),
                    'slot-index': ('MalformedRoute(uint256)', [49]), 'zero-bps': ('MalformedRoute(uint256)', [54]),
                    'over-bps': ('MalformedRoute(uint256)', [54]), 'duplicate-token': ('InvalidTokenTable()', []),
                    'duplicate-output': ('InvalidSlot(uint256)', [1]), 'consumed-slot': ('InvalidConsumption(uint256)', [0]),
                    'duplicate-merge': ('InvalidMerge()', []), 'unclosed-split': ('InvalidConsumption(uint256)', [0]),
                    'payload-junk': ('MalformedRoute(uint256)', [63]), 'truncated-payload': ('MalformedRoute(uint256)', [56])}
        for c in self.config['scenarios']:
            if c['mutation'] != 'route_corruption': continue
            route = routes.encode(self.config['recipes'][c['recipe']], self.network['tokens'], self.adapters)
            bad, error, args = malformed.corrupt(route, c['corruption'])
            self.assertNotEqual(route, bad)
            self.assertEqual((error, args), expected[c['corruption']])
        self.assertEqual(set(expected), set(malformed.KINDS))

    def test_new_rejection_catalog_cannot_omit_or_mislabel_fixture(self):
        for mutation, key, invalid in [('route_corruption', 'corruption', 'unknown'),
                                       ('authorization', 'authorization', 'unknown')]:
            case = next(c for c in self.config['scenarios'] if c['mutation'] == mutation)
            for altered in [dict(case, **{key: invalid}), {k:v for k,v in case.items() if k != key}]:
                config = copy.deepcopy(self.config); config['scenarios'] = [altered]
                with self.assertRaises(RuntimeError): runner.validate_scenarios(config, None)

    def test_authorization_oracle_requires_state_rollback_exact_error_and_sender(self):
        sender, target, hash_ = '0x'+'11'*20, '0x'+'22'*20, '0x'+'aa'*32
        tx = {'canonicalBlockHash': hash_, 'trace': {'output':'0x12345678'},
              'receipt': {'status':'0x0','transactionHash':hash_,'blockHash':hash_,'blockNumber':'0x1',
                          'transactionIndex':'0x0','logs':[],'gasUsed':'0xa','effectiveGasPrice':'0x2'},
              'transaction': {'hash':hash_,'blockHash':hash_,'blockNumber':'0x1','transactionIndex':'0x0',
                              'from':sender,'to':target,'input':'0x11223344','value':'0x0','chainId':hex(5000),
                              'gas':hex(29000000),'nonce':'0x3'}}
        record = {'transactionHash':hash_,'intent':{'sender':sender,'target':target,'data':'0x11223344'},
                  'nonceAfter':4,'controlBefore':{'paused':False},'controlAfter':{'paused':False},
                  'before':{'nativeBalances':{sender:'100'}},'after':{'nativeBalances':{sender:'80'}},'executionActive':0}
        authorization.verify(record, tx, '0x12345678')
        for key, value in [('controlAfter',{'paused':True}),('nonceAfter',3),
                           ('after',{'nativeBalances':{sender:'100'}}),('executionActive',1)]:
            with self.assertRaises(RuntimeError): authorization.verify(dict(record, **{key:value}), tx, '0x12345678')
    def test_adjacent_gas_requires_both_endpoints_and_correct_mined_limit(self):
        witness = {'lower': 20000000, 'upper': 20000001, 'probes': [
            {'gas': 20000000, 'status': 'insufficient'}, {'gas': 20000001, 'status': 'success'}]}
        quote_gas.adjacent(witness, 20000000, True)
        quote_gas.adjacent(witness, 20000001, False)
        for bad, limit, failed in [(dict(witness, upper=20000002), 20000000, True),
                                   (dict(witness, probes=[]), 20000000, True), (witness, 20000001, True)]:
            with self.assertRaises(RuntimeError): quote_gas.adjacent(bad, limit, failed)

    def test_child_oog_requires_real_exhaustion_mode_and_full_quote_input(self):
        q, e = '0x'+'11'*20, '0x'+'22'*20
        adapters = {'gasStatic': {'quoter': q, 'executor': e, 'quoteMode': 1, 'quoteGasLimit': 100000}}
        # The baseline quote is uncapped: it exhausts a forward larger than the registered budget.
        node = {'to': q, 'type': 'STATICCALL', 'input': '0x12345678', 'gas': hex(5000000),
                'gasUsed': hex(5000000), 'output': '0x', 'error': 'out of gas'}
        spec = {'adapter': 'gasStatic', 'optional': False}
        quote_gas.child_trace({'calls': [node]}, spec, adapters, ['0x12345678'], '0x87654321', '0x12345678', '0x87654321')
        for field, value in [('error', 'execution reverted'), ('gasUsed', hex(4999999)),
                             ('type', 'CALL'), ('input', '0x12345678ff')]:
            with self.subTest(field=field), self.assertRaises(RuntimeError):
                quote_gas.child_trace({'calls': [dict(node, **{field: value})]}, spec, adapters,
                                      ['0x12345678'], '0x87654321', '0x12345678', '0x87654321')
        capped = dict(node, gas=hex(100000), gasUsed=hex(100000))
        with self.assertRaisesRegex(RuntimeError, 'uncapped baseline forward'):
            quote_gas.child_trace({'calls': [capped]}, spec, adapters,
                                  ['0x12345678'], '0x87654321', '0x12345678', '0x87654321')

    def test_uncapped_baseline_requires_successful_quote_below_registered_budget(self):
        q = '0x' + '11' * 20
        node = {'to': q, 'type': 'STATICCALL', 'input': '0x12345678', 'gas': hex(900000),
                'gasUsed': hex(150000), 'output': '0x' + (7).to_bytes(32, 'big').hex()}
        quote_gas.uncapped_trace({'calls': [node]}, q, '0x12345678', 20000000)
        for bad, message in [({'calls': []}, 'missing'), ({'calls': [node, node]}, 'missing or repeated'),
                             ({'calls': [dict(node, error='out of gas')]}, 'did not succeed'),
                             ({'calls': [dict(node, output='0x' + '00' * 32)]}, 'did not succeed'),
                             ({'calls': [dict(node, gas=hex(20000000))]}, 'registered budget')]:
            with self.subTest(message=message), self.assertRaisesRegex(RuntimeError, message):
                quote_gas.uncapped_trace(bad, q, '0x12345678', 20000000)

    def setUp(self):
        self.config = json.loads((ROOT / 'test/e2e/scenarios.json').read_text())
        self.network = json.loads((ROOT / 'test/e2e/mantle.json').read_text())
        self.adapters = dict(self.network['adapters'], **self.network.get('testAdapters', {}))

    def test_resource_boundaries_are_measured_from_submitted_bytes(self):
        for case in self.config['scenarios']:
            if 'resourceBoundary' not in case:
                continue
            boundary = case['resourceBoundary']
            recipe = self.config['recipes'][case.get('rejectedRecipe', case['recipe'])]
            route = routes.encode(recipe, self.network['tokens'], self.adapters)
            if case['mutation'] == 'resource_malformed':
                route, offset = resources.malformed(route, boundary['dimension'], boundary['value'])
                self.assertEqual(resources.inspect(route)[boundary['dimension']][-1], (offset, boundary['value']))
            elif boundary['dimension'] == 'routeBytes' and case['mutation']:
                route += '00'
            resources.verify(route, boundary, boundary['limit'])
            with self.assertRaisesRegex(RuntimeError, 'boundary was not exercised'):
                resources.verify(route, dict(boundary, value=boundary['value'] + 1), boundary['limit'])
            with self.assertRaisesRegex(RuntimeError, 'release expectation'):
                resources.verify(route, boundary, boundary['limit'] + 1)

    def test_byte_limit_fixture_executes_only_the_nonzero_remainder(self):
        recipe = self.config['recipes']['route-bytes-max']
        route = routes.encode(recipe, self.network['tokens'], self.adapters)
        self.assertEqual(len(bytes.fromhex(route[2:])), 65536)
        gross, deltas = routes.account_hops(recipe, 1000, [[1, 0, 1, 1000, 1800]], self.adapters)
        self.assertEqual((gross, len(deltas)), (1800, 1))
        with self.assertRaises(AssertionError):
            routes.account_hops(recipe, 1000, [[0, 0, 1, 1000, 1800]], self.adapters)
        bad = copy.deepcopy(recipe)
        bad['instructions'][0]['zeroDataBytes'] = 65532
        with self.assertRaises(ValueError):
            routes.encode(bad, self.network['tokens'], self.adapters)

    def test_invalid_resource_catalog_fails_closed(self):
        original = next(c for c in self.config['scenarios'] if c['id'] == 'resource-instructions-over')
        for fields in [{'resourceBoundary': None}, {'mutation': None}, {'rejectedRecipe': 'missing'},
                       {'resourceBoundary': dict(original['resourceBoundary'], dimension='unknown')},
                       {'resourceBoundary': dict(original['resourceBoundary'], value=-1)}]:
            config = copy.deepcopy(self.config)
            config['scenarios'] = [dict(original, **fields)]
            with self.assertRaises(RuntimeError):
                runner.validate_scenarios(config, None)

    def test_quote_gas_prefix_requires_successful_baseline_and_no_dispatch(self):
        quoter, executor = '0x' + '11' * 20, '0x' + '22' * 20
        adapters = {'a': {'quoter': quoter, 'executor': executor}}
        call = {'to': quoter, 'input': '0x12345678', 'output': '0x' + (7).to_bytes(32, 'big').hex()}
        trace = {'calls': [call]}
        resources.verify_quotes(trace, [(quoter, call['input'])], adapters, '0x12345678', '0x87654321')
        resources.verify_quotes({}, [], adapters, '0x12345678', '0x87654321')
        for bad in [{}, {'calls': [dict(call, error='out of gas')]}, {'calls': [call, call]}]:
            with self.assertRaisesRegex(RuntimeError, 'quote prefix'):
                resources.verify_quotes(bad, [(quoter, call['input'])], adapters, '0x12345678', '0x87654321')
        dispatched = {'calls': [call, {'type': 'DELEGATECALL', 'to': executor, 'input': '0x87654321'}]}
        with self.assertRaisesRegex(RuntimeError, 'dispatched'):
            resources.verify_quotes(dispatched, [(quoter, call['input'])], adapters, '0x12345678', '0x87654321')

    def test_quote_gas_catalog_rejects_wrong_budget_and_prefix(self):
        original = next(c for c in self.config['scenarios'] if c['id'] == 'gas-optional-budget')
        for gas in [{'gasLimit': 0, 'quoted': []}, {'gasLimit': 1000000, 'quoted': ['agni']},
                    {'gasLimit': 1000000, 'quoted': ['moeClassic', 'agni']}]:
            config = copy.deepcopy(self.config)
            config['scenarios'] = [dict(original, quoteGas=gas)]
            with self.assertRaises(RuntimeError):
                runner.validate_scenarios(config, None)

    def test_uncapped_baseline_catalog_fails_closed(self):
        original = next(c for c in self.config['scenarios'] if c['id'] == 'gas-baseline-budget')
        self.assertEqual(original['mutation'], 'baseline_uncapped')
        for fields in [{'uncappedBaseline': {}}, {'uncappedBaseline': {'transactionGas': 29000000}},
                       {'uncappedBaseline': {'transactionGas': 1000000, 'quoted': []}},
                       {'recipe': 'gas-optional-budget'}, {'nativeIn': True}, {'mutation': None}]:
            config = copy.deepcopy(self.config)
            config['scenarios'] = [dict(original, **fields)]
            with self.subTest(fields=fields), self.assertRaises(RuntimeError):
                runner.validate_scenarios(config, None)

    def test_single_route_matches_published_packed_fields(self):
        recipe = {'tokens': ['A', 'B'], 'slots': [0, 1],
                  'instructions': [{'input': 0, 'output': 1, 'adapter': 'pool'}]}
        actual = routes.encode(recipe, {'A': '0x' + '11' * 20, 'B': '0x' + '22' * 20},
                               {'pool': {'id': 1, 'data': ''}})
        self.assertEqual(actual, '0x0102020001' + '11' * 20 + '22' * 20 +
                         '0001' + '0000010004' + '00000000' + '00010000')

    def test_fixture_catalog_encodes_and_filters_without_rpc(self):
        for recipe in self.config['recipes'].values():
            self.assertTrue(routes.encode(recipe, self.network['tokens'], self.adapters).startswith('0x01'))
        self.assertEqual(len(runner.validate_scenarios(self.config, 'split-merge')), 1)
        with self.assertRaisesRegex(RuntimeError, 'unknown scenario'):
            runner.validate_scenarios(self.config, 'not-a-case')

    def test_sequential_oracle_requires_actual_prior_output_and_correct_winners(self):
        recipe = self.config['recipes']['jit-two-hop-roundtrip']
        tokens = self.network['tokens']
        rows = []
        for i, (amount, output, quotes, best) in enumerate([(100, 200, [180, 200, 190], 1),
                                                          (200, 97, [95, 97, 96], 1)]):
            ins = recipe['instructions'][i]
            rows.append({'instruction': i, 'amountIn': str(amount), 'amountOut': str(output),
                         'tokenIn': routes.address(tokens[recipe['tokens'][recipe['slots'][i]]]),
                         'tokenOut': routes.address(tokens[recipe['tokens'][recipe['slots'][i+1]]]),
                         'quotes': [{'adapter': n, 'amountOut': str(q)} for n, q in zip(ins['candidates'], quotes)],
                         'winner': best, 'adapterId': self.adapters[ins['candidates'][best]]['id']})
        hops = [[i, r['winner'], r['adapterId'], int(r['amountIn']), int(r['amountOut'])] for i, r in enumerate(rows)]
        jit.verify_oracle(recipe, 100, hops, rows, self.adapters, tokens)
        for field, value in [('amountIn', '100'), ('winner', 0), ('amountOut', '98'), ('tokenIn', tokens['USDT'])]:
            bad = copy.deepcopy(rows); bad[1][field] = value
            with self.subTest(field=field), self.assertRaises(RuntimeError):
                jit.verify_oracle(recipe, 100, hops, bad, self.adapters, tokens)
        with self.assertRaisesRegex(RuntimeError, 'linear'):
            jit.linear_recipe(self.config['recipes']['split_merge'])

    def test_failed_winner_trace_requires_completed_pool_swap_and_no_fallback(self):
        executor, pool = '0x'+'11'*20, '0x'+'22'*20
        adapters = {'test': {'executor': executor}}
        expected = [{'executor': executor, 'pool': pool, 'input': '0x1234'}]
        failure = {'type': 'DELEGATECALL', 'to': executor, 'input': '0x1234', 'error': 'execution reverted',
                   'output': '0xaabbccdd', 'calls': [{'type': 'CALL', 'to': pool, 'input': '0xdeadbeef0000'}]}
        trace = {'calls': [failure]}
        jit.verify_failed_dispatch(trace, expected, adapters, '0xaabbccdd', '0xdeadbeef')
        with_callback = copy.deepcopy(trace)
        with_callback['calls'][0]['calls'].append({'type': 'DELEGATECALL', 'to': executor, 'input': '0xcbcbcbcb'})
        jit.verify_failed_dispatch(with_callback, expected, adapters, '0xaabbccdd', '0xdeadbeef')
        quoter = '0x'+'33'*20
        quoted = copy.deepcopy(trace)
        quoted['calls'].insert(0, {'type': 'STATICCALL', 'to': quoter, 'input': '0x11112222', 'output': '0x'+(50).to_bytes(32,'big').hex()})
        quote_expected = [{'quoter': quoter, 'input': '0x11112222', 'amountOut': '50'}]
        quoted_adapters = {'test': dict(adapters['test'], quoter=quoter)}
        jit.verify_failed_dispatch(quoted, expected, quoted_adapters, '0xaabbccdd', '0xdeadbeef', quote_expected)
        quoted['calls'][0]['output'] = '0x'+(1).to_bytes(32,'big').hex()
        with self.assertRaisesRegex(RuntimeError, 'quote return differs'):
            jit.verify_failed_dispatch(quoted, expected, quoted_adapters, '0xaabbccdd', '0xdeadbeef', quote_expected)
        for mutation in ['fallback', 'no-pool', 'pool-failed', 'wrong-error', 'wrong-input']:
            bad = copy.deepcopy(trace); node = bad['calls'][0]
            if mutation == 'fallback': bad['calls'].append(copy.deepcopy(failure))
            elif mutation == 'no-pool': node['calls'] = []
            elif mutation == 'pool-failed': node['calls'][0]['error'] = 'reverted'
            elif mutation == 'wrong-error': node['output'] = '0x00000000'
            else: node['input'] = '0x4321'
            with self.subTest(mutation=mutation), self.assertRaises(RuntimeError):
                jit.verify_failed_dispatch(bad, expected, adapters, '0xaabbccdd', '0xdeadbeef')

    def test_sequential_oracle_catalog_rejects_unsupported_graph_and_flags(self):
        for fields in [{'sequentialJit': 'yes'}, {'sequentialJit': True, 'recipe': 'split_merge'},
                       {'sequentialJit': False, 'mutation': 'winner_failure'},
                       {'sequentialJit': True, 'recipe': 'jit-two-hop-roundtrip', 'nativeIn': True}]:
            config = copy.deepcopy(self.config)
            config['scenarios'][0].update(fields)
            with self.assertRaises(RuntimeError): runner.validate_scenarios(config, None)

    def test_split_merge_uses_frozen_base_and_actual_hop_outputs(self):
        recipe = self.config['recipes']['split_merge']
        hops = [[0, 0, 3, 375001, 5001], [1, 0, 1, 625002, 7001], [2, 0, 2, 12002, 33333]]
        gross, deltas = routes.account_hops(recipe, 1000003, hops, self.adapters)
        self.assertEqual(gross, 33333)
        self.assertEqual(deltas[-1][3], 12002)
        for index, field in [(0, 3), (1, 0), (2, 3), (2, 2)]:
            bad = copy.deepcopy(hops); bad[index][field] += 1
            with self.assertRaises(AssertionError):
                routes.account_hops(recipe, 1000003, bad, self.adapters)

    def test_zero_split_still_produces_a_slot(self):
        recipe = self.config['recipes']['split_merge']
        gross, _ = routes.account_hops(recipe, 1, [[1, 0, 1, 1, 7], [2, 0, 2, 7, 9]], self.adapters)
        self.assertEqual(gross, 9)

    def test_merge_then_split_uses_frozen_merged_output_and_sums_terminals(self):
        recipe = self.config['recipes']['merge-then-split']
        hops = [[0, 0, 3, 375001, 5001], [1, 0, 1, 625002, 7001],
                [2, 0, 2, 4800, 2000], [3, 0, 2, 7202, 3000]]
        gross, deltas = routes.account_hops(recipe, 1000003, hops, self.adapters)
        self.assertEqual(gross, 5000)
        self.assertEqual([d[3] for d in deltas[2:]], [4800, 7202])
        for index, field in [(2, 3), (3, 3), (1, 4)]:
            bad = copy.deepcopy(hops); bad[index][field] += 1
            with self.assertRaises(AssertionError):
                routes.account_hops(recipe, 1000003, bad, self.adapters)

    def test_shared_pool_branches_remain_separate_ledger_movements(self):
        for name, first, second in [('shared-pool-split', 375000, 625000),
                                     ('shared-pool-split-reversed', 625000, 375000)]:
            hops = [[0, 0, 3, first, 5001], [1, 0, 3, second, 8003], [2, 0, 2, 13004, 7777]]
            gross, deltas = routes.account_hops(self.config['recipes'][name], 1000000, hops, self.adapters)
            self.assertEqual(gross, 7777)
            self.assertEqual(deltas[0][0]['id'], deltas[1][0]['id'])
            self.assertEqual(deltas[0][3] + deltas[1][3], 1000000)

    def test_jit_conditions_require_the_named_market_boundary(self):
        for condition, quotes, threshold, winner in [('tie', [10000, 10000], 0, 0),
                ('threshold-blocked', [10000, 10100], 101, 0),
                ('threshold-met', [10000, 10100], 100, 1)]:
            runner.verify_jit_condition(condition, quotes, threshold, winner)
        for condition, quotes, threshold, winner in [('tie', [10000, None], 0, 0),
                ('tie', [10000, 10000], 0, 1), ('tie', [10000, 9999], 0, 0),
                ('threshold-blocked', [10000, 10000], 101, 0),
                ('threshold-blocked', [10000, 10100], 100, 0),
                ('threshold-met', [10000, 10100], 101, 0),
                ('threshold-met', [10000, None], 100, 0)]:
            with self.subTest(condition=condition, quotes=quotes), self.assertRaisesRegex(RuntimeError, 'not exercised'):
                runner.verify_jit_condition(condition, quotes, threshold, winner)

    def test_jit_condition_cannot_be_silently_ignored_by_catalog(self):
        for condition, recipe, mutation in [('unknown', 'jit', None), ('tie', 'multihop', None),
                                            ('tie', 'jit', 'minimum')]:
            bad = copy.deepcopy(self.config)
            bad['scenarios'][0].update(recipe=recipe, mutation=mutation, expectedJitCondition=condition)
            with self.assertRaises(RuntimeError):
                runner.validate_scenarios(bad, None)

    def test_fee_and_exact_boundary_conditions_need_observed_evidence(self):
        req = {'minAmountOut': 99}
        runner.verify_swap_expectations({'feeBps': 100, 'feeCondition': 'positive', 'netEqualsMinimum': True,
                                         'blockTimestamp': 1000}, req, 100, 1000, (100, 1, 99))
        runner.verify_swap_expectations({'feeBps': 1, 'feeCondition': 'zero'}, req, 1, 1000, (55, 0, 55))
        invalid = [({'feeBps': 1}, 25, 1000, None, 'configured fee boundary'),
                   ({'blockTimestamp': 1000}, 100, 999, None, 'deadline boundary'),
                   ({'netEqualsMinimum': True}, 100, 1000, (101, 1, 100), 'exact minimum boundary'),
                   ({'feeCondition': 'zero'}, 0, 1000, (55, 0, 55), 'fee rounding boundary'),
                   ({'feeCondition': 'zero'}, 1, 1000, (0, 0, 0), 'fee rounding boundary'),
                   ({'feeCondition': 'zero'}, 1, 1000, (10000, 1, 9999), 'fee rounding boundary'),
                   ({'feeCondition': 'positive'}, 1, 1000, (55, 0, 55), 'positive fee boundary')]
        for expectation, rate, timestamp, amounts, reason in invalid:
            with self.subTest(expectation=expectation), self.assertRaisesRegex(RuntimeError, reason):
                runner.verify_swap_expectations(expectation, req, rate, timestamp, amounts)

    def test_invalid_fee_fixture_cannot_silently_use_default_policy(self):
        for fields in [{'feeBps': 0}, {'feeBps': 10000}, {'feeBps': True}, {'feeBps': '25'},
                       {'feeCondition': 'zero'}, {'feeBps': 25, 'feeCondition': 'unknown'}]:
            bad = copy.deepcopy(self.config)
            bad['scenarios'][0].update(mutation='fee', **fields)
            with self.assertRaises(RuntimeError):
                runner.validate_scenarios(bad, None)
        for rate in (1, 9999):
            good = copy.deepcopy(self.config)
            good['scenarios'][0].update(mutation='fee', feeBps=rate, feeCondition='positive')
            runner.validate_scenarios(good, None)

    def test_jit_winner_must_identify_a_submitted_adapter(self):
        recipe = self.config['recipes']['jit']
        gross, _ = routes.account_hops(recipe, 100, [[0, 2, 4, 100, 110]], self.adapters)
        self.assertEqual(gross, 110)
        with self.assertRaises(AssertionError):
            routes.account_hops(recipe, 100, [[0, 2, 6, 100, 110]], self.adapters)

    def test_decoder_and_encoder_reject_ambiguous_fields(self):
        with self.assertRaises(ValueError): routes.words('0x01')
        with self.assertRaises(ValueError): routes.address('0x12')
        with self.assertRaises(ValueError): routes.uint(256, 1)
        with self.assertRaises(ValueError): routes.uint(True, 1)
        for members in [[2, 1], [1, 1], [1]]:
            recipe = copy.deepcopy(self.config['recipes']['split_merge'])
            recipe['instructions'][2]['members'] = members
            with self.assertRaises(ValueError): routes.encode(recipe, self.network['tokens'], self.adapters)

    def test_node_guard_rejects_remote_replaced_or_dead_endpoints(self):
        class Node:
            def poll(self): return None
        r = runner.Runner.__new__(runner.Runner); r.node = Node(); r.port = 12345
        for endpoint in ['https://rpc.mantle.xyz', 'http://localhost:12345', 'http://127.0.0.1:9999']:
            r.rpc_url = endpoint
            with self.assertRaises(RuntimeError): r.guard()
        r.rpc_url = 'http://127.0.0.1:12345'; r.guard()
        r.node = None
        with self.assertRaises(RuntimeError): r.guard()

    def test_tool_environment_cannot_redirect_rpc_or_signer(self):
        overrides = {'ETH_RPC_URL': 'https://wrong.invalid', 'FOUNDRY_PROFILE': 'wrong',
                     'DEPLOY_RPC_URL': 'https://wrong.invalid', 'CAST_ASYNC': 'true',
                     'DEPLOYER_PRIVATE_KEY': 'unexpected', 'BASH_ENV': '/wrong'}
        with patch.dict(os.environ, overrides):
            env = runner.clean_env()
        for key in overrides: self.assertNotIn(key, env)

    def test_empty_duplicate_and_unknown_mutations_fail_closed(self):
        for update in [[], [self.config['scenarios'][0]] * 2]:
            bad = dict(self.config, scenarios=update)
            with self.assertRaises(RuntimeError): runner.validate_scenarios(bad, None)
        bad = copy.deepcopy(self.config); bad['scenarios'][0]['mutation'] = 'arbitrary-code'
        with self.assertRaises(RuntimeError): runner.validate_scenarios(bad, None)

    def test_failed_preflight_replaces_latest_success_without_rpc(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'test/e2e').mkdir(parents=True)
            (root / 'test/e2e/mantle.json').write_text(json.dumps(self.network))
            (root / 'test/e2e/scenarios.json').write_text(json.dumps(self.config))
            (root / 'deployments/e2e').mkdir(parents=True)
            (root / 'deployments/e2e/latest.json').write_text('{"status":"success"}')
            with patch.object(runner, 'ROOT', root), patch.object(runner.shutil, 'which', return_value='/test/tool'), patch.object(runner, 'json_rpc', side_effect=AssertionError('unexpected RPC')):
                r = runner.Runner('missing-scenario')
                self.assertEqual(r.run(), 1)
                self.assertEqual(r.report['status'], 'failed')
                self.assertIn('unknown scenario', r.report['error'])
                self.assertEqual(json.loads((root / 'deployments/e2e/latest.json').read_text())['status'], 'failed')

    def test_endpoint_credentials_are_redacted_from_reports(self):
        r = runner.Runner.__new__(runner.Runner)
        r.upstream = 'https://user:password@example.invalid/private-token'
        message = r.redact('failed ' + r.upstream + ' https://other.invalid/private-token ' + runner.DEV_KEY)
        for secret in ['password', 'private-token', runner.DEV_KEY]: self.assertNotIn(secret, message)

    def test_transaction_value_preserves_explicit_zero_and_checks_bounds(self):
        req = {'tokenIn': runner.NATIVE, 'amountIn': 100}
        self.assertEqual(runner.transaction_value(req), 100)
        self.assertEqual(runner.transaction_value(dict(req, transactionValue=0)), 0)
        self.assertEqual(runner.transaction_value(dict(req, tokenIn='erc20')), 0)
        for value in [-1, 2**256, True, '1']:
            with self.assertRaises(RuntimeError): runner.transaction_value(dict(req, transactionValue=value))

    def test_revert_arguments_cannot_pass_on_selector_alone(self):
        selector = '0x08c379a0'
        runner.verify_revert(selector + 'abcd', selector, selector + 'abcd')
        with self.assertRaisesRegex(RuntimeError, 'arguments'):
            runner.verify_revert(selector + 'abce', selector, selector + 'abcd')
        for value in [None, '', '0x12345678abcd']:
            with self.assertRaisesRegex(RuntimeError, 'selector'):
                runner.verify_revert(value, selector)

    def test_expected_quote_failures_cannot_name_baseline_or_unrelated_adapter(self):
        for failures in [['agni'], ['moeLB'], ['oku', 'oku'], 'oku']:
            bad = copy.deepcopy(self.config)
            case = next(c for c in bad['scenarios'] if c['id'] == 'jit-optional-unavailable')
            case['expectedQuoteFailures'] = failures
            with self.assertRaises(RuntimeError): runner.validate_scenarios(bad, None)

    def test_reapproval_handles_tokens_requiring_zero_reset(self):
        r = runner.Runner.__new__(runner.Runner)
        r.router = 'router'
        allowance, updates = [9], []
        r.number = lambda *args: allowance[0]
        r.abi = lambda signature, spender, amount: amount
        def token_send(user, token, amount, **kwargs):
            if allowance[0] and amount:
                raise RuntimeError('nonzero allowance change forbidden')
            allowance[0] = amount
            updates.append(amount)
        r.send = token_send
        r.approve_exact('user', 'token', 5)
        self.assertEqual(updates, [0, 5])
        r.approve_exact('user', 'token', 0)
        self.assertEqual(updates, [0, 5, 0])

    def test_interruption_stops_remaining_scenarios_and_records_non_success(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(runner, 'ROOT', Path(directory)):
            r = runner.Runner()
            r.work = Path(directory)
            r.profile = {}
            r.baseline_engine = 'engine'
            r.cases = [{'id': 'first'}, {'id': 'must-not-run'}]
            r.report['expectedScenarioCount'] = 2
            r.prepare_environment = r.start_node = r.deploy = r.fund = lambda: None
            r.rpc = lambda method, params=None: 'snapshot' if method == 'evm_snapshot' else True
            attempted = []
            def interrupt(case):
                attempted.append(case['id'])
                raise runner.RunInterrupted('test interruption')
            r.scenario = interrupt
            self.assertEqual(r.run(), 1)
            self.assertEqual(attempted, ['first'])
            self.assertEqual(r.report['status'], 'interrupted')
            self.assertEqual(r.report['executedScenarioCount'], 1)
            self.assertEqual(r.report['passedScenarioCount'], 0)
            self.assertEqual(json.loads((r.out.parent / 'latest.json').read_text())['status'], 'interrupted')

    def test_mined_transaction_and_receipt_identity_are_fully_bound(self):
        sender, target = '0x' + '11' * 20, '0x' + '22' * 20
        txhash, blockhash = '0x' + '33' * 32, '0x' + '44' * 32
        def attempt(mutation=None, creation=False):
            destination = None if creation else target
            mined = {'from': sender, 'to': destination, 'input': '0x1234', 'value': '0x7',
                     'chainId': '0x1388', 'nonce': '0x3', 'hash': txhash, 'gas': hex(29_000_000),
                     'blockHash': blockhash, 'blockNumber': '0x10', 'transactionIndex': '0x0'}
            receipt = {'from': sender, 'to': destination, 'transactionHash': txhash, 'status': '0x1',
                       'blockHash': blockhash, 'blockNumber': '0x10', 'transactionIndex': '0x0'}
            if mutation:
                group, field, value = mutation
                (mined if group == 'mined' else receipt)[field] = value
            r = runner.Runner.__new__(runner.Runner)
            r.network, r.report, r.group = {'chainId': 5000}, {'transactions': []}, 'test'
            r.guard = r.save = lambda: None
            nonces = iter(['0x3', '0x4'])
            def rpc(method, params=None):
                if method == 'eth_gasPrice': return '0x3b9aca00'
                if method == 'eth_getTransactionCount': return next(nonces)
                if method == 'eth_sendTransaction': return txhash
                if method == 'eth_getTransactionReceipt': return receipt
                if method == 'eth_getBlockByNumber': return {'hash': blockhash, 'number': '0x10', 'transactions': [txhash]}
                if method == 'eth_getTransactionByHash': return mined
                raise AssertionError('unexpected RPC method')
            r.rpc = rpc
            return r.send(sender, destination, '0x1234', 7)
        attempt()
        attempt(creation=True)
        for mutation in [('mined','gas',hex(1000000)), ('mined','to',sender), ('mined','value','0x8'), ('mined','chainId','0x1'),
                         ('mined','nonce','0x4'), ('mined','hash',blockhash), ('mined','from',target),
                         ('mined','input','0x1235'), ('mined','blockHash',txhash),
                         ('receipt','transactionHash',blockhash), ('receipt','transactionIndex','0x1'),
                         ('receipt','blockNumber','0x11'), ('receipt','status','0x2'), ('receipt','to',sender)]:
            with self.subTest(mutation=mutation), self.assertRaises(RuntimeError):
                attempt(mutation)

    def test_effectiveness_check_preserves_input_and_invalidates_stale_output(self):
        with tempfile.TemporaryDirectory() as directory:
            source, output = Path(directory) / 'source.json', Path(directory) / 'result.json'
            source.write_text('{"status":"failed"}')
            with self.assertRaisesRegex(RuntimeError, 'overwrite'):
                effectiveness.assess(source, source)
            self.assertEqual(source.read_text(), '{"status":"failed"}')
            output.write_text('{"status":"success","passed":true}')
            self.assertEqual(effectiveness.assess(source, output), 1)
            self.assertEqual(json.loads(output.read_text())['status'], 'failed')
            self.assertFalse(json.loads(output.read_text())['passed'])

    def test_effectiveness_check_rejects_changed_oracle_before_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / 'source.json'
            source.write_text(json.dumps({'status': 'success', 'completeSuite': True,
                'scenarios': [{'id': c['id'], 'status': 'passed'} for c in self.config['scenarios']],
                'source': {'fileHashes': {'tools/e2e/runner.py': 'stale'}}}))
            with patch.object(effectiveness, 'cast', side_effect=AssertionError('replay must not start')):
                with self.assertRaisesRegex(RuntimeError, 'current oracle/config'):
                    effectiveness.Archive(source)


if __name__ == '__main__':
    unittest.main(verbosity=2)
