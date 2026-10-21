"""Official SafeL2 1.5.0 signatures and governed operations on owned local forks."""
import base64
import copy
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tarfile
from functools import lru_cache

from authorization import controls
from jit import flatten
from routes import address, words
from upgrades import ZERO, word, ROUTER_PACKED

ZERO_ADDRESS = '0x' + '00' * 20
ARCHIVE_SHA256 = '6ffc8ccbd8c5de2a9909bd072a4bb677b4d84b25f126757bdec9f26ef732fc29'
VENDOR = 'test/e2e/vendor/safe-1.5.0'
EXEC = 'execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)'
HASH = 'getTransactionHash(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,uint256)'
FIELDS = [('to','address'),('value','uint256'),('data','bytes'),('operation','uint8'),('safeTxGas','uint256'),
          ('baseGas','uint256'),('gasPrice','uint256'),('gasToken','address'),('refundReceiver','address'),('nonce','uint256')]
SAFE_TYPE = 'SafeTx(' + ','.join(t+' '+n for n,t in FIELDS) + ')'
DOMAIN_TYPE = 'EIP712Domain(uint256 chainId,address verifyingContract)'
BAD_SIGNATURES = ('insufficient','duplicate','reversed','outsider','wrong-chain','wrong-wallet','altered-data')
LABELS = {
 'signatures': list(BAD_SIGNATURES) + ['schedule-valid','stale-signature','execute-early','execute-ready'],
 'lifecycle': ['governance-direct','operator-governance','operator-resume','adapter-schedule','adapter-execute',
               'fee-register-schedule','fee-register-execute','fee-select-schedule','fee-select-execute',
               'engine-schedule','engine-execute','operator-resume-engine'],
 'failure-recovery': ['schedule-valid','inner-failure','stale-signature','execute-ready'],
 'single-owner': ['insufficient','schedule-valid','execute-ready','operator-resume','operator-replay'],
}
KINDS = tuple(LABELS)


def require(value, message):
    if not value: raise RuntimeError(message)


def fixtures(root, keccak):
    directory = Path(root) / VENDOR
    manifest = json.loads((directory/'manifest.json').read_text())
    blob = (directory/'safe-smart-account-1.5.0.tgz').read_bytes()
    require(hashlib.sha256(blob).hexdigest() == ARCHIVE_SHA256 == manifest['archiveSha256'], 'Safe archive hash mismatch')
    require('sha512-'+base64.b64encode(hashlib.sha512(blob).digest()).decode() == manifest['integrity'], 'Safe archive integrity mismatch')
    result = {}
    with tarfile.open(fileobj=io.BytesIO(blob), mode='r:gz') as archive:
        for name, meta in manifest['contracts'].items():
            raw = archive.extractfile(meta['artifact']).read()
            require(hashlib.sha256(raw).hexdigest() == meta['artifactSha256'], 'Safe artifact hash mismatch')
            a = json.loads(raw)
            require(not a['linkReferences'] and not a['deployedLinkReferences'], 'unexpected Safe link references')
            if 'canonicalDeployment' in meta:
                require(keccak(a['deployedBytecode']) == meta['canonicalDeployment']['codeHash'], 'Safe published runtime mismatch')
            result[name] = a
    require(set(result) == {'SafeL2','SafeProxy','SafeProxyFactory'}, 'Safe fixture inventory mismatch')
    return result


def typed_data(wallet, tx, chain_id=5000):
    return {'types': {'EIP712Domain':[{'name':'chainId','type':'uint256'},{'name':'verifyingContract','type':'address'}],
                      'SafeTx':[{'name':n,'type':t} for n,t in FIELDS]},
            'primaryType':'SafeTx', 'domain':{'chainId':chain_id,'verifyingContract':wallet}, 'message':copy.deepcopy(tx)}


def digest(typed, abi, keccak):
    domain = typed['domain']; tx = typed['message']
    domain_hash = keccak('0x'+abi('f(bytes32,uint256,address)', keccak(DOMAIN_TYPE), domain['chainId'], domain['verifyingContract'])[10:])
    values = [keccak(SAFE_TYPE)] + [keccak(tx[n]) if n=='data' else tx[n] for n,t in FIELDS]
    struct_hash = keccak('0x'+abi('f(bytes32,address,uint256,bytes32,uint8,uint256,uint256,uint256,address,address,uint256)', *values)[10:])
    return keccak('0x1901'+domain_hash[2:]+struct_hash[2:])


@lru_cache(maxsize=4096)
def verify_signature(signer, hash_, signature):
    from runner import clean_env
    p = subprocess.run(['cast','wallet','verify','--no-hash','--address',signer,hash_,signature],
                       env=clean_env(), text=True, capture_output=True, timeout=30)
    require(p.returncode == 0 and 'valid' in p.stdout.lower() and 'invalid' not in p.stdout.lower(), 'Safe signature evidence invalid')


def tx_values(tx): return [tx[n] for n,t in FIELDS if n!='nonce']


def sign(r, wallet, tx, owners, mode=None):
    from runner import MNEMONIC
    typed = typed_data(wallet, tx)
    indexes = list(owners)
    if mode=='wrong-chain': typed['domain']['chainId']=5003
    elif mode=='wrong-wallet': typed['domain']['verifyingContract']=r.router
    elif mode=='altered-data': typed['message']['data']='0x12345678'
    elif mode=='outsider': indexes[-1]=10
    items=[]
    for index in indexes:
        signature = r.command('safe-sign', ['cast','wallet','sign','--data',json.dumps(typed),'--mnemonic',MNEMONIC,'--mnemonic-index',str(index)])
        require(len(signature)==132 and signature[-2:] in ('1b','1c'), 'expected EOA typed-data signature')
        items.append({'signer':r.accounts[index],'signature':signature})
    items.sort(key=lambda x:int(x['signer'],16))
    if mode=='insufficient': items=items[:-1]
    elif mode=='duplicate': items=[items[0],items[0]]
    elif mode=='reversed': items.reverse()
    return {'typedData':typed,'signatures':items}


def safe_state(r, wallet):
    return {'owners':r.view(wallet,'getOwners()'), 'threshold':r.number(wallet,'getThreshold()'),
            'singleton':r.view(wallet,'masterCopy()'), 'nonce':r.number(wallet,'nonce()'),
            'codeHash':r.hash(r.rpc('eth_getCode',[wallet,'latest']))}


def business(r, req, env, plan):
    result = controls(r,req,[])
    result['routerPacked'] = r.rpc('eth_getStorageAt',[r.router,ROUTER_PACKED,'latest'])
    result['safeGovernance'] = safe_state(r,env['governance'])
    result['safeOperator'] = safe_state(r,env['operator'])
    if plan:
        result['operationTimestamp'] = r.number(r.timelock,'getTimestamp(bytes32)',plan['operation'])
    return result


def make_plan(r, target, data, action, **effect):
    salt=r.hash('0x'+(r.group+':'+action).encode().hex())
    args=(target,0,data,ZERO,salt)
    return dict(target=target,data=data,action=action,effect=effect,salt=salt,delay=int(r.base_envs['GOVERNANCE_DELAY_SECONDS']),
                operation=r.view(r.timelock,'hashOperation(address,uint256,bytes,bytes32,bytes32)',*args))


def plan_data(r, plan, phase):
    args=(plan['target'],0,plan['data'],ZERO,plan['salt'])
    return r.abi('schedule(address,uint256,bytes,bytes32,bytes32,uint256)',*args,plan['delay']) if phase=='schedule' else r.abi('execute(address,uint256,bytes,bytes32,bytes32)',*args)


def execute_safe(r, req, env, label, target, data, action='none', plan=None, phase=None,
                 wallet_kind='governance', outcome='success', error=None, signatures=None, safe_gas=0):
    wallet=env[wallet_kind]
    tx=dict(to=target,value=0,data=data,operation=0,safeTxGas=safe_gas,baseGas=0,gasPrice=0,
            gasToken=ZERO_ADDRESS,refundReceiver=ZERO_ADDRESS,nonce=r.number(wallet,'nonce()'))
    signed=signatures or sign(r,wallet,tx,env[wallet_kind+'OwnerIndexes'],label if label in BAD_SIGNATURES else None)
    outer=r.abi(EXEC,*tx_values(tx),'0x'+''.join(i['signature'][2:] for i in signed['signatures']))
    observed=dict(req,payer=r.accounts[0],recipient=wallet)
    record=dict(scenario=r.group,label=label,environment=env,router=r.router,registry=r.registry,timelock=r.timelock,
                treasury=r.treasury,wallet=wallet,walletKind=wallet_kind,relayer=r.accounts[0],safeTx=tx,action=action,
                plan=plan,phase=phase,outcome=outcome,error=error,outerData=outer,**signed,
                safeHash=r.view(wallet,HASH,*tx_values(tx),tx['nonce']),
                controlBefore=business(r,req,env,plan),before=r.state_json(r.snapshot(observed)))
    receipt,_=r.send(r.accounts[0],wallet,outer,expected=outcome!='reverted',label='safe-'+label)
    mined=r.report['transactions'][-1]
    mined['trace']=r.rpc('debug_traceTransaction',[receipt['transactionHash'],{'tracer':'callTracer'}])
    record.update(transactionHash=receipt['transactionHash'],controlAfter=business(r,req,env,plan),
                  after=r.state_json(r.snapshot(observed)),executionActive=r.number(r.router,'executionActive()'),
                  nonceAfter=int(r.rpc('eth_getTransactionCount',[r.accounts[0],'latest']),16),
                  block=r.rpc('eth_getBlockByNumber',[receipt['blockNumber'],False]),assertions='failed')
    r.report.setdefault('safeChecks',[]).append(record)
    verify(record,mined,r.abi,r.hash,verify_signature)
    record['assertions']='passed';r.save()
    return signed


def verify(a, tx, abi, keccak, signature_check=verify_signature):
    label=a['label']
    expected_outcome=('inner-failure' if label=='inner-failure' else 'reverted' if label in BAD_SIGNATURES or label in ('stale-signature','operator-replay','execute-early','governance-direct','operator-governance') else 'success')
    require(a['outcome']==expected_outcome, 'Safe scenario outcome mismatch')
    expected_error=(abi('Error(string)','GS020' if label=='insufficient' else 'GS026') if label in BAD_SIGNATURES or label in ('stale-signature','operator-replay') else
                    abi('Unauthorized()') if label in ('governance-direct','operator-governance') else
                    abi('TimelockUnexpectedOperationState(bytes32,bytes32)',a['plan']['operation'],word(4)) if label in ('execute-early','inner-failure') else None)
    require(a['error']==expected_error,'Safe expected error mismatch')
    rc,mt=tx['receipt'],tx['transaction']; reverted=a['outcome']=='reverted'; success=a['outcome']=='success'
    require(a['outcome'] in ('success','reverted','inner-failure'), 'unknown Safe outcome')
    require(int(rc['status'],16)==int(not reverted), 'Safe outer receipt status mismatch')
    require(a['transactionHash']==rc['transactionHash']==mt['hash'] and tx['canonicalBlockHash']==rc['blockHash']==mt['blockHash']
            and rc['blockNumber']==mt['blockNumber'] and rc['transactionIndex']==mt['transactionIndex'], 'Safe receipt identity mismatch')
    require(mt['from'].lower()==a['relayer'] and mt['to'].lower()==a['wallet'] and mt['input']==a['outerData']
            and int(mt['value'],16)==0 and int(mt['chainId'],16)==5000 and int(mt['gas'],16)==29000000
            and a['nonceAfter']==int(mt['nonce'],16)+1, 'Safe transaction identity mismatch')
    block=a['block']; require(block['hash']==rc['blockHash'] and block['number']==rc['blockNumber']
            and block['transactions'][int(rc['transactionIndex'],16)]==rc['transactionHash'], 'Safe block binding mismatch')
    env=a['environment']; safe_tx=a['safeTx']; wallet=a['wallet']
    require(wallet==env[a['walletKind']] and a['relayer'] not in env['governanceOwners']+env['operatorOwners'], 'Safe relayer or wallet mismatch')
    require(all(safe_tx[k]==0 for k in ('value','operation','baseGas','gasPrice'))
            and safe_tx['gasToken']==safe_tx['refundReceiver']==ZERO_ADDRESS, 'Safe transaction payment/mode mismatch')
    joined='0x'+''.join(i['signature'][2:] for i in a['signatures'])
    require(a['outerData']==abi(EXEC,*tx_values(safe_tx),joined), 'Safe signature calldata binding mismatch')
    require(a['safeHash']==digest(typed_data(wallet,safe_tx),abi,keccak), 'Safe transaction digest mismatch')
    signed_hash=digest(a['typedData'],abi,keccak)
    for entry in a['signatures']: signature_check(entry['signer'],signed_hash,entry['signature'])
    expected_typed=typed_data(wallet,safe_tx);label=a['label']
    if label=='wrong-chain': expected_typed['domain']['chainId']=5003
    elif label=='wrong-wallet': expected_typed['domain']['verifyingContract']=a['router']
    elif label=='altered-data': expected_typed['message']['data']='0x12345678'
    elif label in ('stale-signature','operator-replay'): expected_typed['message']['nonce']-=1
    require(a['typedData']==expected_typed, 'Safe signed domain/intent mismatch')
    owners=env[a['walletKind']+'Owners'];signers=[s['signer'] for s in a['signatures']];threshold=env['threshold']
    if label=='insufficient': require(len(signers)==threshold-1,'Safe threshold fixture missing')
    elif label=='duplicate': require(len(signers)==2 and signers[0]==signers[1] and signers[0] in owners,'Safe duplicate fixture missing')
    elif label=='reversed': require(signers==sorted(owners,key=lambda x:int(x,16),reverse=True),'Safe order fixture missing')
    elif label=='outsider': require(len(signers)==threshold and len(set(signers)-set(owners))==1,'Safe outsider fixture missing')
    else: require(signers==sorted(owners,key=lambda x:int(x,16)), 'Safe signer set mismatch')
    key='safeGovernance' if a['walletKind']=='governance' else 'safeOperator'
    for k,name in [('safeGovernance','governance'),('safeOperator','operator')]:
        s=a['controlBefore'][k]
        require(words(s['owners'])[1]==len(env[name+'Owners']) and [address(n) for n in words(s['owners'])[2:]]==env[name+'Owners']
                and s['threshold']==threshold and s['singleton']==word(int(env['singleton'],16))
                and s['codeHash']==env['proxyCodeHash'], 'Safe configuration mismatch')
    require(a['controlBefore'][key]['nonce']==safe_tx['nonce'], 'Safe signing nonce mismatch')
    calls=list(flatten(tx['trace']))
    delegates=[n for n in calls if n.get('type')=='DELEGATECALL' and n.get('to','').lower()==env['singleton'] and n.get('input')==a['outerData']]
    require(len(delegates)==1,'Safe singleton dispatch missing')
    target_calls=[n for n in calls if n.get('type')=='CALL' and n.get('to','').lower()==safe_tx['to'] and n.get('input')==safe_tx['data']]
    invalid_signature=label in BAD_SIGNATURES or label in ('stale-signature','operator-replay')
    require(len(target_calls)==int(not invalid_signature),'Safe target dispatch mismatch')
    if target_calls: require(bool(target_calls[0].get('error'))==(not success),'Safe inner call outcome mismatch')
    expected=copy.deepcopy(a['controlBefore'])
    expected[key]['nonce']+=int(not reverted)
    plan=a['plan']
    if label in ('execute-early','inner-failure'):
        require(1 < expected['operationTimestamp'] > int(block['timestamp'],16), 'Safe early operation not pending')
    if plan:
        args=(plan['target'],0,plan['data'],ZERO,plan['salt'])
        require(plan['operation']==keccak('0x'+abi('f(address,uint256,bytes,bytes32,bytes32)',*args)[10:]), 'Safe Timelock operation binding mismatch')
        expected_data=(abi('schedule(address,uint256,bytes,bytes32,bytes32,uint256)',*args,plan['delay']) if a['phase']=='schedule'
                       else abi('execute(address,uint256,bytes,bytes32,bytes32)',*args))
        require(safe_tx['to']==a['timelock'] and safe_tx['data']==expected_data, 'Safe Timelock calldata mismatch')
        if success:
            if a['phase']=='schedule':
                require(expected['operationTimestamp']==0,'Safe operation already scheduled')
                expected['operationTimestamp']=int(block['timestamp'],16)+plan['delay']
            else:
                require(1<expected['operationTimestamp']<=int(block['timestamp'],16),'Safe executed before delay')
                expected['operationTimestamp']=1
                nodes=[n for n in calls if n.get('type')=='CALL' and n.get('to','').lower()==plan['target'] and n.get('input')==plan['data']]
                require(len(nodes)==1 and not nodes[0].get('error'),'Safe governed target call missing')
    if success:
        action=a['action'];effect=plan['effect'] if plan else {}
        if action=='roles':
            expected[a['router']+':guardian():()']=word(int(effect['guardian'],16))
            require(plan['data']==abi('setRoles(address,address)',env['operator'],effect['guardian']),'Safe role intent mismatch')
        elif action=='resume':
            expected[a['router']+':paused():()']=word(0)
            require(safe_tx['to']==a['router'] and safe_tx['data']==abi('setPaused(bool)','false'),'Safe resume intent mismatch')
        elif action=='enable-adapter':
            k=a['registry']+':getAdapter(uint16):(1,)';values=words(expected[k]);require(values[4]==0,'Safe adapter was not disabled');values[4]=1
            expected[k]='0x'+''.join(word(v)[2:] for v in values)
            require(plan['data']==abi('enableAdapter(uint16)',1),'Safe adapter intent mismatch')
        elif action=='fee-select':
            expected[a['router']+':currentFeePolicy(uint8):(1,)']=effect['policy']
            require(plan['data']==abi('setCurrentFeePolicy(uint8,bytes32)',1,effect['policy']),'Safe fee selection mismatch')
        elif action=='fee-register':
            require(plan['data']==abi('registerFeePolicy((uint8,uint16,address))','(1,25,'+a['treasury']+')'),'Safe fee registration mismatch')
            events=[l for l in rc['logs'] if l['address'].lower()==a['router'] and l['topics'][0]==keccak('FeePolicyRegistered(bytes32,uint8,uint16,address)')]
            require(len(events)==1 and events[0]['topics'][1:]==[effect['policy'],word(1)] and words(events[0]['data'])==[25,int(a['treasury'],16)],'Safe fee registration event missing')
        elif action=='engine':
            expected[a['router']+':engine():()']=word(int(effect['engine'],16))
            k=a['router']+':executionVersion():()'
            require(a['controlAfter'][k]!=expected[k] and a['controlAfter'][k]!=ZERO,'Safe engine version did not change')
            expected[k]=a['controlAfter'][k];expected['routerPacked']=word(((int(expected['routerPacked'],16)>>160)+1)<<160 | int(effect['engine'],16))
            require(plan['data']==abi('setEngine(address)',effect['engine']),'Safe engine intent mismatch')
        else: require(action=='none','unknown Safe state transition')
    require(expected==a['controlAfter'],'Safe preserved state mismatch')
    events=[l for l in rc['logs'] if l['address'].lower()==wallet and l['topics'][0] in (keccak('ExecutionSuccess(bytes32,uint256)'),keccak('ExecutionFailure(bytes32,uint256)'))]
    if reverted:
        require(not rc['logs'] and tx['trace'].get('output')==a['error'],'Safe exact revert/log mismatch')
    else:
        require(len(events)==1 and events[0]['topics']==[keccak('ExecutionSuccess(bytes32,uint256)' if success else 'ExecutionFailure(bytes32,uint256)'),a['safeHash']]
                and words(events[0]['data'])==[0], 'Safe execution event mismatch')
        require(tx['trace'].get('output')==word(int(success)), 'Safe returned success mismatch')
    if a['error'] and not invalid_signature:
        require(target_calls[0].get('output')==a['error'],'Safe inner exact revert mismatch')
    balances=copy.deepcopy(a['before']);balances['nativeBalances'][a['relayer']]=str(int(balances['nativeBalances'][a['relayer']])-int(rc['gasUsed'],16)*int(rc['effectiveGasPrice'],16))
    require(balances==a['after'],'Safe observed funds changed')
    require(a['executionActive']==0,'Safe left execution active')


def setup(r, threshold):
    artifacts=fixtures(r.work,r.hash)
    deployment_hashes={}
    def deploy(name):
        receipt,_=r.send(r.accounts[0],data=artifacts[name]['bytecode'],label='deploy-official-'+name)
        deployment_hashes[name]=receipt['transactionHash']
        deployed=address(receipt['contractAddress'])
        require(r.rpc('eth_getCode',[deployed,'latest']).lower()==artifacts[name]['deployedBytecode'].lower(),'Safe deployed runtime differs from official artifact')
        return deployed
    singleton,factory=deploy('SafeL2'),deploy('SafeProxyFactory')
    env=dict(deploymentHashes=deployment_hashes,setupHashes={},scenario=r.group,version='1.5.0',threshold=threshold,singleton=singleton,factory=factory,
             singletonCodeHash=r.hash(artifacts['SafeL2']['deployedBytecode']),factoryCodeHash=r.hash(artifacts['SafeProxyFactory']['deployedBytecode']),
             proxyCodeHash=r.hash(artifacts['SafeProxy']['deployedBytecode']),archiveSha256=ARCHIVE_SHA256)
    for name,indexes in [('governance',[1,2][:threshold]),('operator',[3,4][:threshold])]:
        owners=[r.accounts[i] for i in indexes]
        init=r.abi('setup(address[],uint256,address,bytes,address,address,uint256,address)',
                   '['+','.join(owners)+']',threshold,ZERO_ADDRESS,'0x',ZERO_ADDRESS,ZERO_ADDRESS,0,ZERO_ADDRESS)
        receipt,_=r.send(r.accounts[0],factory,r.abi('createProxyWithNonce(address,bytes,uint256)',singleton,init,1 if name=='governance' else 2),label='create-official-safe-'+name)
        env['setupHashes'][name]=receipt['transactionHash']
        logs=[l for l in receipt['logs'] if l['address'].lower()==factory and l['topics'][0]==r.hash('ProxyCreation(address,address)')]
        require(len(logs)==1 and len(logs[0]['topics'])==2 and words(logs[0]['data'])==[int(singleton,16)],'Safe proxy creation event missing')
        wallet=address(int(logs[0]['topics'][1],16));env[name]=wallet;env[name+'Owners']=owners;env[name+'OwnerIndexes']=indexes
        require(r.rpc('eth_getCode',[wallet,'latest']).lower()==artifacts['SafeProxy']['deployedBytecode'].lower(),'Safe proxy runtime differs')
        config=safe_state(r,wallet)
        require(config['threshold']==threshold and config['nonce']==0 and words(config['owners'])[1:]==[len(owners)]+[int(a,16) for a in owners]
                and config['singleton']==word(int(singleton,16)), 'Safe setup configuration mismatch')
        require(r.view(wallet,'VERSION()')=='0x'+r.abi('f(string)','1.5.0')[10:],'Safe version mismatch')
    roles=[r.view(r.timelock,role+'()') for role in ('PROPOSER_ROLE','EXECUTOR_ROLE','CANCELLER_ROLE')]
    for role in roles:
        r.governance(r.timelock,r.abi('grantRole(bytes32,address)',role,env['governance']),'safe-grant-'+role[2:10])
    r.governance(r.router,r.abi('setRoles(address,address)',env['operator'],r.guardian),'install-safe-operator')
    # The previous test wallet relinquishes all proposal/execution/cancellation roles atomically.
    targets='['+','.join([r.timelock]*3)+']';values='[0,0,0]'
    data='['+','.join(r.abi('revokeRole(bytes32,address)',role,r.gov) for role in roles)+']'
    salt=r.hash('0x'+(r.group+':handoff').encode().hex());args=(targets,values,data,ZERO,salt)
    r.wallet(r.gov,r.gov_owners,r.timelock,r.abi('scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)',*args,int(r.base_envs['GOVERNANCE_DELAY_SECONDS'])),'handoff-schedule')
    r.rpc('evm_increaseTime',[int(r.base_envs['GOVERNANCE_DELAY_SECONDS'])+1]);r.rpc('evm_mine')
    r.wallet(r.gov,r.gov_owners,r.timelock,r.abi('executeBatch(address[],uint256[],bytes[],bytes32,bytes32)',*args),'handoff-execute')
    env['roleBindings']={role:[r.number(r.timelock,'hasRole(bytes32,address)',role,a) for a in (env['governance'],r.gov,env['operator'])] for role in roles}
    require(all(values==[1,0,0] for values in env['roleBindings'].values()),'Safe authority handoff failed')
    r.report.setdefault('safeEnvironments',[]).append(env);r.save()
    return env


def execute(r, case):
    kind=case['safe'];env=setup(r,1 if kind=='single-owner' else 2)
    recipe,req,route=r.prepare(case)
    def call(label,plan,phase,**kwargs):
        return execute_safe(r,req,env,label,r.timelock,plan_data(r,plan,phase),
                            action=plan['action'] if phase=='execute' else 'none',plan=plan,phase=phase,**kwargs)
    def mature(plan):
        ready=r.number(r.timelock,'getTimestamp(bytes32)',plan['operation'])
        now=int(r.rpc('eth_getBlockByNumber',['latest',False])['timestamp'],16)
        r.rpc('evm_setNextBlockTimestamp',[max(ready,now+1)]);r.rpc('evm_mine')
    def governed(prefix,plan):
        call(prefix+'-schedule',plan,'schedule');mature(plan);call(prefix+'-execute',plan,'execute')
    if kind in ('signatures','failure-recovery','single-owner'):
        plan=make_plan(r,r.router,r.abi('setRoles(address,address)',env['operator'],r.other),'roles',guardian=r.other)
        if kind in ('signatures','single-owner'):
            for mode in BAD_SIGNATURES if kind=='signatures' else ('insufficient',):
                call(mode,plan,'schedule',outcome='reverted',error=r.abi('Error(string)','GS020' if mode=='insufficient' else 'GS026'))
        signed=call('schedule-valid',plan,'schedule')
        if kind=='signatures':
            call('stale-signature',plan,'schedule',signatures=signed,outcome='reverted',error=r.abi('Error(string)','GS026'))
            err=r.abi('TimelockUnexpectedOperationState(bytes32,bytes32)',plan['operation'],word(4))
            retry=call('execute-early',plan,'execute',outcome='reverted',error=err)
            mature(plan);call('execute-ready',plan,'execute',signatures=retry)
        elif kind=='failure-recovery':
            err=r.abi('TimelockUnexpectedOperationState(bytes32,bytes32)',plan['operation'],word(4))
            signed=call('inner-failure',plan,'execute',safe_gas=1000000,outcome='inner-failure',error=err)
            call('stale-signature',plan,'execute',safe_gas=1000000,signatures=signed,outcome='reverted',error=r.abi('Error(string)','GS026'))
            mature(plan);call('execute-ready',plan,'execute',safe_gas=1000000)
        else:
            mature(plan);call('execute-ready',plan,'execute')
            r.send(r.other,r.router,r.abi('setPaused(bool)','true'),label='safe-guardian-pause')
            data=r.abi('setPaused(bool)','false')
            signed=execute_safe(r,req,env,'operator-resume',r.router,data,action='resume',wallet_kind='operator')
            execute_safe(r,req,env,'operator-replay',r.router,data,action='resume',wallet_kind='operator',signatures=signed,
                         outcome='reverted',error=r.abi('Error(string)','GS026'))
    else:
        execute_safe(r,req,env,'governance-direct',r.router,r.abi('setRoles(address,address)',env['operator'],r.other),
                     outcome='reverted',error=r.abi('Unauthorized()'))
        execute_safe(r,req,env,'operator-governance',r.registry,r.abi('enableAdapter(uint16)',1),wallet_kind='operator',
                     outcome='reverted',error=r.abi('Unauthorized()'))
        r.send(r.guardian,r.router,r.abi('setPaused(bool)','true'),label='safe-guardian-pause')
        execute_safe(r,req,env,'operator-resume',r.router,r.abi('setPaused(bool)','false'),action='resume',wallet_kind='operator')
        r.send(r.registry_guardian,r.registry,r.abi('disableAdapter(uint16)',1),label='safe-guardian-disable')
        governed('adapter',make_plan(r,r.registry,r.abi('enableAdapter(uint16)',1),'enable-adapter'))
        policy=r.view(r.router,'hashFeePolicy((uint8,uint16,address))','(1,25,'+r.treasury+')')
        governed('fee-register',make_plan(r,r.router,r.abi('registerFeePolicy((uint8,uint16,address))','(1,25,'+r.treasury+')'),'fee-register',policy=policy))
        governed('fee-select',make_plan(r,r.router,r.abi('setCurrentFeePolicy(uint8,bytes32)',1,policy),'fee-select',policy=policy))
        r.swap(recipe,req,route,'FeePolicyMismatch()')
        recipe,req,route=r.prepare(case)
        # Track old and new Engine balances before the governed implementation switch.
        limits='('+','.join(r.base_envs[k] for k in ('ROUTER_MAX_INSTRUCTIONS','ROUTER_MAX_JIT_CANDIDATES','ROUTER_MAX_MERGE_INPUTS','ROUTER_MAX_ROUTE_BYTES','ROUTER_MAX_QUOTE_GAS','ROUTER_QUOTE_GAS_RESERVE'))+')'
        r.engine=r.create('RouterEngine.sol','RouterEngine','constructor(address,address,(uint16,uint8,uint8,uint32,uint32,uint32))',r.router,r.registry,limits)
        r.send(r.guardian,r.router,r.abi('setPaused(bool)','true'),label='safe-pause-for-engine')
        governed('engine',make_plan(r,r.router,r.abi('setEngine(address)',r.engine),'engine',engine=r.engine))
        execute_safe(r,req,env,'operator-resume-engine',r.router,r.abi('setPaused(bool)','false'),action='resume',wallet_kind='operator')
        version=r.view(r.router,'executionVersion()')
        r.swap(recipe,req,route,'ExecutionVersionMismatch(bytes32,bytes32)',[req['executionVersion'],version])
    recipe,req,route=r.prepare(case)
    r.swap(recipe,req,route,expectations={'feeBps':25,'feeCondition':'positive'} if kind=='lifecycle' else None)


def verify_inventory(report, cases, artifacts, abi, keccak):
    checks=report.get('safeChecks',[]);environments=report.get('safeEnvironments',[]);count=0;expected_cases=[]
    def tx_for(scenario,hash_):
        found=[t for t in report['transactions'] if t['scenario']==scenario and t['receipt']['transactionHash']==hash_]
        require(len(found)==1,'Safe setup receipt missing or ambiguous')
        return found[0]
    for case in cases:
        if case['mutation']!='safe':continue
        expected_cases.append(case['id'])
        selected=[e for e in environments if e['scenario']==case['id']]
        require(len(selected)==1,'Safe environment inventory mismatch');env=selected[0]
        require(env['version']=='1.5.0' and env['archiveSha256']==ARCHIVE_SHA256
                and env['threshold']==(1 if case['safe']=='single-owner' else 2),'Safe fixture/configuration mismatch')
        require(set(env['roleBindings'])=={keccak(role) for role in ('PROPOSER_ROLE','EXECUTOR_ROLE','CANCELLER_ROLE')}
                and all(values==[1,0,0] for values in env['roleBindings'].values()),'Safe governance handoff witness missing')
        for name,field in [('SafeL2','singleton'),('SafeProxyFactory','factory')]:
            require(env[field+'CodeHash']==keccak(artifacts[name]['deployedBytecode']),'Safe runtime provenance mismatch')
            t=tx_for(case['id'],env['deploymentHashes'][name]);m=t['transaction'];rc=t['receipt']
            require(m['input']==artifacts[name]['bytecode'] and m['to'] is None and int(rc['status'],16)==1
                    and address(rc['contractAddress'])==env[field],'Safe deployment bytecode mismatch')
        require(env['proxyCodeHash']==keccak(artifacts['SafeProxy']['deployedBytecode']),'Safe proxy provenance mismatch')
        for name in ('governance','operator'):
            owners=env[name+'Owners'];require(len(owners)==env['threshold'] and len(set(owners))==len(owners),'Safe owner inventory mismatch')
            init=abi('setup(address[],uint256,address,bytes,address,address,uint256,address)','['+','.join(owners)+']',env['threshold'],ZERO_ADDRESS,'0x',ZERO_ADDRESS,ZERO_ADDRESS,0,ZERO_ADDRESS)
            expected=abi('createProxyWithNonce(address,bytes,uint256)',env['singleton'],init,1 if name=='governance' else 2)
            t=tx_for(case['id'],env['setupHashes'][name]);rc=t['receipt']
            require(t['transaction']['input']==expected and address(t['transaction']['to'])==env['factory'] and int(rc['status'],16)==1,'Safe setup calldata mismatch')
            logs=[l for l in rc['logs'] if l['address'].lower()==env['factory'] and l['topics'][0]==keccak('ProxyCreation(address,address)')]
            require(len(logs)==1 and logs[0]['topics'][1:]==[word(int(env[name],16))] and words(logs[0]['data'])==[int(env['singleton'],16)],'Safe setup event mismatch')
        require(not set(env['governanceOwners']) & set(env['operatorOwners']),'Safe owner roles overlap')
        rows=[a for a in checks if a['scenario']==case['id']]
        require([a['label'] for a in rows]==LABELS[case['safe']],'Safe evidence inventory mismatch')
        nonces={'safeGovernance':0,'safeOperator':0}
        for a in rows:
            require(a['environment']==env and a['router']==report['deployment']['router'] and a['registry']==report['deployment']['registry']
                    and a['timelock']==report['deployment']['timelock'],'Safe environment binding mismatch')
            if a['plan']:require(a['plan']['delay']==int(report['releaseParameters']['GOVERNANCE_DELAY_SECONDS']),'Safe profile delay mismatch')
            for name in nonces:
                require(a['controlBefore'][name]['nonce']==nonces[name],'Safe nonce chain mismatch')
                nonces[name]=a['controlAfter'][name]['nonce']
        if case['safe']=='signatures':
            early,ready=rows[-2:]
            require(early['outerData']==ready['outerData'] and early['safeHash']==ready['safeHash'],'Safe reverted execution did not reuse signatures')
        if case['safe']=='failure-recovery':
            failed,replay,ready=rows[1:]
            require(failed['outerData']==replay['outerData'] and failed['safeHash']!=replay['safeHash']
                    and failed['plan']==ready['plan'] and failed['safeHash']!=ready['safeHash'], 'Safe failure retry/replay binding mismatch')
        count+=len(rows)
    require(count==len(checks) and sorted(expected_cases)==sorted(e['scenario'] for e in environments),'unexpected Safe evidence')


def faults():
    return [
        ('safe-inner-failure-marked-success','safe-failure-recovery','inner-failure',
         lambda a,t:a.__setitem__('outcome','success'),'scenario outcome'),
        ('safe-inner-failure-nonce-not-consumed','safe-failure-recovery','inner-failure',
         lambda a,t:a['controlAfter']['safeGovernance'].__setitem__('nonce',a['controlBefore']['safeGovernance']['nonce']),'preserved state'),
        ('safe-signature-rejection-nonce-consumed','safe-signatures','duplicate',
         lambda a,t:a['controlAfter']['safeGovernance'].__setitem__('nonce',1),'preserved state'),
        ('safe-inner-failure-operation-consumed','safe-failure-recovery','inner-failure',
         lambda a,t:a['controlAfter'].__setitem__('operationTimestamp',1),'preserved state'),
        ('safe-wrong-domain-witness','safe-signatures','wrong-chain',
         lambda a,t:a['typedData']['domain'].__setitem__('chainId',5000),'signature evidence'),
        ('safe-missing-success-event','safe-single-owner','execute-ready',
         lambda a,t:t['receipt'].__setitem__('logs',[]),'execution event'),
        ('safe-one-owner-threshold-wrong','safe-single-owner','schedule-valid',
         lambda a,t:a['controlBefore']['safeGovernance'].__setitem__('threshold',2),'configuration mismatch'),
        ('safe-singleton-dispatch-missing','safe-signatures','schedule-valid',
         lambda a,t:t.__setitem__('trace',{'calls':[]}), 'singleton dispatch'),
        ('safe-observed-funds-leak','safe-lifecycle','operator-resume',
         lambda a,t:a['after']['nativeBalances'].__setitem__(a['relayer'],a['before']['nativeBalances'][a['relayer']]),'observed funds'),
        ('safe-replay-outer-success','safe-signatures','stale-signature',
         lambda a,t:t['receipt'].__setitem__('status','0x1'),'outer receipt'),
        ('safe-inner-failure-return-true','safe-failure-recovery','inner-failure',
         lambda a,t:t['trace'].__setitem__('output',word(1)),'returned success'),
        ('safe-signature-bytes-corrupted','safe-signatures','schedule-valid',
         lambda a,t:a['signatures'][0].__setitem__('signature','0x'+'00'*65),'signature calldata'),
    ]
