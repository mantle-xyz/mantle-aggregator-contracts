#!/usr/bin/env python3
"""Compute backend-compatible AdapterRevision v1 from public deployment bindings.

Offline only: no RPC, signing, broadcasting or private deployment profile input.
Input is a DeployAdapters manifest (the six bootstrap sources), a single-source manifest such as
DeployPropAmmAdapter's, or a public integration-5003.json handoff.
"""
import argparse
from functools import lru_cache
import json
import os
from pathlib import Path
import re
import subprocess

TAG = 'mantle-aggregator.adapter-revision.v1'
ABI = 'f(bytes32,uint256,bytes32,address,address,address,uint8,bytes32,uint8,bytes4)'
SOURCES = {
    'moeClassic': ('MOE_CLASSIC', 'merchantmoe-classic', 'univ2.empty.v1', 1, 1, '0x00000000'),
    'moeLB': ('MOE_LB', 'merchantmoe-lb-2.2', 'lb.binstep-u16.v1', 1, 1, '0x00000000'),
    'agni': ('AGNI', 'agni-v3', 'univ3.fee-u24.v1', 2, 3, '0x5bee97a3'),
    'fluxion': ('FLUXION', 'fluxion-v3', 'univ3.fee-u24.v1', 2, 3, '0xfa461e33'),
    'oku': ('OKU', 'oku-v3', 'univ3.fee-u24.v1', 2, 3, '0xfa461e33'),
    'fusionX': ('FUSIONX', 'fusionx-v3', 'univ3.fee-u24.v1', 2, 3, '0xae067e0f'),
}
# Sources deployed and registered one at a time after bootstrap. paymentKind 2 is allowance pull.
# PropAMM's inputs are agreed with the backend in docs/mantle-sepolia-integration/PROPAMM_ADAPTER.md;
# its factory binding is the Venue's immutable factory().
ADDED_SOURCES = {
    'mantlePropAmm': ('MANTLE_PROPAMM', 'mantle-propamm-v4', 'propamm.empty.v1', 1, 2, '0x00000000'),
}
ALL_SOURCES = {**SOURCES, **ADDED_SOURCES}


def require(condition, message):
    if not condition: raise ValueError(message)


@lru_cache(maxsize=256)
def cast(*args):
    # Offline operations cannot inherit RPC, signer or Foundry overrides.
    env = {k:v for k,v in os.environ.items() if not k.upper().startswith(('ETH_', 'CAST_', 'FOUNDRY_', 'DAPP_'))}
    result = subprocess.run(['cast', *map(str,args)], env=env, text=True, capture_output=True, timeout=30)
    if result.returncode: raise ValueError('Offline ABI/Keccak operation failed')
    return result.stdout.strip().lower()


def address(value, field):
    require(isinstance(value,str) and re.fullmatch(r'0x[0-9a-fA-F]{40}',value) and int(value,16)>0,
            field + ' must be a nonzero address')
    return value.lower()


def compute(chain_id, source, entry):
    require(type(chain_id) is int and 0 < chain_id < 2**256, 'chainId must be a positive uint256')
    require(source in ALL_SOURCES, 'Unknown source')
    variable,key,schema,mode,payment,callback = ALL_SOURCES[source]
    observed_mode = entry.get('quoteMode',entry.get('quote_mode'))
    require(type(observed_mode) is int and observed_mode==mode, 'Source quote mode mismatch')
    observed_callback = entry.get('callbackSelector',entry.get('callback_selector')) or '0x00000000'
    require(isinstance(observed_callback,str) and observed_callback.lower()==callback, 'Source callback selector mismatch')
    values = {'chainId':chain_id,'deploymentKey':key,
              **{field:address(entry.get(field),field) for field in ('factory','executor','quoter')},
              'quoteMode':mode,'payloadSchema':schema,'paymentKind':payment,'callbackSelector':callback}
    require(values['executor']!=values['quoter'], 'Executor and quoter must differ')
    encoded = cast('abi-encode',ABI,cast('keccak',TAG),str(chain_id),cast('keccak',key),
                   values['factory'],values['executor'],values['quoter'],str(mode),cast('keccak',schema),str(payment),callback)
    return {'source':source,'revision':cast('keccak',encoded),'input':values,'abiEncoded':encoded,
            'environmentVariable':'ADAPTER_'+variable+'_REVISION'}


def build(manifest):
    require(isinstance(manifest,dict), 'Expected a public JSON manifest')
    require('wallets' not in manifest, 'Private deployment profiles are not accepted')
    if 'protocol' in manifest:
        # The handoff lists every registered source: the six bootstrap ones and any added later.
        chain_id=manifest['chain_id']; entries=manifest['protocol']['adapters']
        require(isinstance(entries,dict) and all(name in ALL_SOURCES for name in entries),'Unknown source')
        require(all(name in entries for name in SOURCES),'Missing adapter deployment')
        names=[name for name in ALL_SOURCES if name in entries]
    else:
        chain_id=manifest['chainId'];entries=manifest;sources=manifest.get('sources')
        # DeployAdapters always deploys the six; an added source has a manifest of its own.
        require(sources==list(SOURCES) or (isinstance(sources,list) and len(sources)==1 and sources[0] in ADDED_SOURCES),
                'Deployment sources/order mismatch')
        require(all(name in entries for name in sources),'Missing adapter deployment')
        names=sources
    rows=[compute(chain_id,name,entries[name]) for name in names]
    require(len({r['input']['factory'] for r in rows})==len(rows),'Duplicate factory binding')
    require(len({r['input'][field] for r in rows for field in ('executor','quoter')})==2*len(rows),'Duplicate adapter contract binding')
    return {'schema':TAG,'chainId':chain_id,'scope':'Computed offline from supplied public bindings; verify live code and registration before use.',
            'excludedFields':['adapterId','quoteGasLimit','executorCodehash','quoterCodehash','quoteModelVersion','trackerVersion'],
            'revisions':rows,'envs':{r['environmentVariable']:r['revision'] for r in rows}}


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--manifest',required=True,type=Path,help='Public DeployAdapters manifest or integration handoff JSON')
    p.add_argument('--output',required=True,type=Path,help='New JSON output path')
    p.add_argument('--check-env',type=Path,help='Public JSON object containing envs to compare; no private YAML profiles')
    a=p.parse_args()
    result=build(json.loads(a.manifest.read_text()))
    if a.check_env:
        expected=json.loads(a.check_env.read_text())
        require('wallets' not in expected,'Private deployment profiles are not accepted')
        require(all(expected['envs'].get(k)==v for k,v in result['envs'].items()),'Configured AdapterRevision mismatch')
    with a.output.open('x') as f:json.dump(result,f,indent=2);f.write('\n')
    print('Computed',len(result['revisions']),'AdapterRevision v1 value(s):',a.output)
    for row in result['revisions']: print(' ',row['source'],row['revision'])


if __name__=='__main__': main()
