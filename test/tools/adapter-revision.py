#!/usr/bin/env python3
"""Offline backend AdapterRevision conformance and fail-closed input tests."""
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[2]
spec=importlib.util.spec_from_file_location('revision',ROOT/'tools/adapter-revision.py')
revision=importlib.util.module_from_spec(spec);spec.loader.exec_module(revision)


class RevisionTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.vectors=json.loads((ROOT/'test/fixtures/adapter-revisions.json').read_text())['vectors']

    def manifest(self):
        return {'chainId':5003,'sources':list(revision.SOURCES),**{v['source']:dict(v['input']) for v in self.vectors}}

    def test_six_backend_vectors_and_exact_static_abi_encoding(self):
        for vector in self.vectors:
            with self.subTest(source=vector['source']):
                result=revision.compute(5003,vector['source'],vector['input'])
                self.assertEqual(result['revision'],vector['revision'])
                self.assertEqual(result['abiEncoded'],vector['abiEncoded'])
                self.assertEqual(len(bytes.fromhex(result['abiEncoded'][2:])),320)
                self.assertEqual(result['abiEncoded'][-64:],vector['input']['callbackSelector'][2:]+'00'*28)

    def test_chain_and_deployed_addresses_change_identity(self):
        v=self.vectors[2];baseline=v['revision']
        self.assertNotEqual(revision.compute(5000,v['source'],v['input'])['revision'],baseline)
        for field in ('factory','executor','quoter'):
            data=dict(v['input']);data[field]='0x'+'11'*20
            self.assertNotEqual(revision.compute(5003,v['source'],data)['revision'],baseline)

    def test_ids_gas_codehash_and_backend_model_versions_do_not_change_revision(self):
        for v in self.vectors:
            data=dict(v['input'],id=100,adapterId=100,quoteGasLimit=1,executorCodehash='0x'+'ff'*32,
                      quoterCodehash='0x'+'ff'*32,quoteModelVersion=999,trackerVersion=999)
            self.assertEqual(revision.compute(5003,v['source'],data)['revision'],v['revision'])

    def test_invalid_bindings_fail_closed(self):
        v=self.vectors[2]
        for change in ({'executor':'0x'+'00'*20},{'quoter':None},{'factory':'wrong'},
                       {'quoteMode':1},{'quoteMode':True},{'callbackSelector':'0xfa461e33'},
                       {'quoter':v['input']['executor']}):
            with self.subTest(change=change),self.assertRaises(ValueError):
                revision.compute(5003,v['source'],dict(v['input'],**change))
        for chain in (0,-1,2**256,True,'5003'):
            with self.assertRaises(ValueError):revision.compute(chain,v['source'],v['input'])

    def test_manifest_and_public_handoff_have_identical_output(self):
        manifest=self.manifest()
        handoff={'chain_id':5003,'protocol':{'adapters':{}}}
        for v in self.vectors:
            data=dict(v['input']);data['quote_mode']=data.pop('quoteMode');data['callback_selector']=data.pop('callbackSelector')
            handoff['protocol']['adapters'][v['source']]=data
        self.assertEqual(revision.build(manifest),revision.build(handoff))

    def test_duplicate_sources_or_private_profiles_are_rejected(self):
        for mutation in ('wallets','missing','duplicate-factory','duplicate-contract','order'):
            m=self.manifest()
            if mutation=='wallets':m['wallets']={}
            elif mutation=='missing':del m['agni']
            elif mutation=='duplicate-factory':m['agni']['factory']=m['oku']['factory']
            elif mutation=='duplicate-contract':m['agni']['executor']=m['oku']['executor']
            else:m['sources'].reverse()
            with self.subTest(mutation=mutation),self.assertRaises(ValueError):revision.build(m)

    # The Sepolia PropAMM deployment; the value was recomputed independently with cast.
    PROPAMM={'factory':'0x58d8377fA954D82c1589029bE0D6cf06876FF968','executor':'0x189fB61d56e631423c2fE7f86663b1acB6aeBe34',
             'quoter':'0x11b06aF6513BeA4582D635f313aB722fb5b7b02C','quoteMode':1,
             'venue':'0xA6A55433ab418bb13ef577ccA134eE3F0D5b96a5'}
    PROPAMM_REVISION='0xfb5892625d758764b7045342c8ce00bd1b8fb2206e2e13d855030564526d5c02'

    def test_propamm_single_source_manifest(self):
        result=revision.build({'chainId':5003,'deployer':'0x'+'d3'*20,'sources':['mantlePropAmm'],'mantlePropAmm':dict(self.PROPAMM)})
        self.assertEqual([r['source'] for r in result['revisions']],['mantlePropAmm'])
        row=result['revisions'][0]
        self.assertEqual(row['revision'],self.PROPAMM_REVISION)
        self.assertEqual(row['input']['deploymentKey'],'mantle-propamm-v4')
        self.assertEqual(row['input']['payloadSchema'],'propamm.empty.v1')
        self.assertEqual(row['input']['paymentKind'],2)
        self.assertEqual(row['input']['callbackSelector'],'0x00000000')
        self.assertEqual(result['envs'],{'ADAPTER_MANTLE_PROPAMM_REVISION':self.PROPAMM_REVISION})
        # The Venue is recorded beside the binding but is not a revision input.
        self.assertEqual(revision.compute(5003,'mantlePropAmm',dict(self.PROPAMM,venue='0x'+'11'*20))['revision'],
                         self.PROPAMM_REVISION)

    def test_propamm_rejects_wrong_mode_callback_and_mixed_manifests(self):
        for change in ({'quoteMode':2},{'callbackSelector':'0xfa461e33'},{'quoter':self.PROPAMM['executor']}):
            with self.subTest(change=change),self.assertRaises(ValueError):
                revision.compute(5003,'mantlePropAmm',dict(self.PROPAMM,**change))
        for sources in (['mantlePropAmm','mantlePropAmm'],['agni'],list(revision.SOURCES)+['mantlePropAmm'],['unknown']):
            m=dict(self.manifest(),sources=sources,mantlePropAmm=dict(self.PROPAMM))
            with self.subTest(sources=sources),self.assertRaises(ValueError):revision.build(m)

    def test_handoff_with_added_source_keeps_bootstrap_revisions(self):
        handoff={'chain_id':5003,'protocol':{'adapters':{}}}
        for v in self.vectors:handoff['protocol']['adapters'][v['source']]=dict(v['input'])
        six=revision.build(handoff)
        handoff['protocol']['adapters']['mantlePropAmm']=dict(self.PROPAMM,callback_selector=None)
        seven=revision.build(handoff)
        self.assertEqual(seven['revisions'][:6],six['revisions'])
        self.assertEqual(seven['envs']['ADAPTER_MANTLE_PROPAMM_REVISION'],self.PROPAMM_REVISION)
        handoff['protocol']['adapters']['unknown']=dict(self.PROPAMM)
        with self.assertRaises(ValueError):revision.build(handoff)
        del handoff['protocol']['adapters']['unknown'];del handoff['protocol']['adapters']['agni']
        with self.assertRaises(ValueError):revision.build(handoff)

    def test_cli_refuses_mismatch_and_existing_output(self):
        with tempfile.TemporaryDirectory() as folder:
            folder=Path(folder);manifest=folder/'manifest.json';output=folder/'result.json';env=folder/'env.json'
            manifest.write_text(json.dumps(self.manifest()));env.write_text(json.dumps({'envs':{}}))
            cmd=['python3',str(ROOT/'tools/adapter-revision.py'),'--manifest',str(manifest),'--output',str(output)]
            bad=subprocess.run(cmd+['--check-env',str(env)],capture_output=True)
            self.assertNotEqual(bad.returncode,0);self.assertFalse(output.exists())
            good=subprocess.run(cmd,capture_output=True);self.assertEqual(good.returncode,0)
            original=output.read_bytes();again=subprocess.run(cmd,capture_output=True)
            self.assertNotEqual(again.returncode,0);self.assertEqual(output.read_bytes(),original)


if __name__=='__main__':unittest.main(verbosity=2)
