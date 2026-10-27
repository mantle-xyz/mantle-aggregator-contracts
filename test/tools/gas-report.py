#!/usr/bin/env python3
"""Offline regression fixtures for the gas evidence validator; no RPC or Forge required."""
import copy
import importlib.util
import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("gas_report_under_test", ROOT / "tools/gas-report.py")
REPORT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REPORT)
BLOCK = 101698859
BLOCK_HASH = "0x" + "ab" * 32
FACTORIES = {venue: "0x" + f"{10 + i:02x}" * 20 for i, venue in enumerate(REPORT.VENUES)}
EXECUTE_KEYS = (
    "execute_fixed_1_tokens_2", "execute_fixed_8_tokens_9", "execute_fixed_32_tokens_33",
    "execute_fixed_1_bytes_65536", "execute_jit_1_quotes_9_static",
    "execute_jit_1_quotes_9_sandbox", "execute_jit_32_quotes_288_sandbox",
    "execute_jit_32_tokens_33_bytes_65536", "execute_jit_1_quotes_9_burn_1980000",
    "execute_split_4_merge_4", "execute_split_merge_32_slots_48",
)


def resource_fixture():
    tests = {f"test_{key}()": {"status": "Success", "decoded_logs": [f"{key}: 123456"]}
             for key in EXECUTE_KEYS}
    for tokens, slots in ((2, 2), (33, 33), (2, 48)):
        prefix = f"check_balances_tokens_{tokens}_slots_{slots}"
        tests[f"test_{prefix}()"] = {"status": "Success", "decoded_logs": [
            f"{prefix}_cold_storage_estimate: 100000", f"{prefix}_warm_estimate: 50000"]}
    tests["testEncodingMaximumSlotsCannotContainUnusedSlots()"] = {"status": "Success", "decoded_logs": []}
    tests["testUnusedTokensAtEncodingLimitRejected()"] = {"status": "Success", "decoded_logs": []}
    return {"test/engine/ResourceGas.t.sol:EngineResourceGasTest": {"test_results": tests}}


def quote_fixture():
    cases = [{"success": i < 8, "jitBaselineVerified": True, "gasUsed": 100000 if i < 8 else 200000,
              "amountIn": 1000, "amountOut": 1000 if i < 8 else 0,
              "gasLimited": False, "cappedSuccess": i < 8, "cappedGasUsed": 100000 if i < 8 else 200000,
              "cappedReturnSelector": "0x00000000" if i < 8 else "0x08c379a0",
              "returnSelector": "0x00000000" if i < 8 else "0x08c379a0"} for i in range(16)]
    return {"chainId": 5000, "blockNumber": BLOCK, "blockHash": BLOCK_HASH, "venue": "AGNI", "factory": FACTORIES["AGNI"],
            "cases": cases, "successfulSamples": 8, "failedSamples": 8,
            "maxSuccessGas": 100000, "maxRevertGas": 200000,
            "suggestedQuoteGas": 300000, "probeGas": 2000000, "retryGas": 30000000,
            "quoteGasCeiling": 20000000, "gasLimitedSamples": 0,
            "availableAtCapSamples": 8, "unavailableAtCapSamples": 8}


def calibration_fixture():
    quotes = []
    for venue in REPORT.VENUES:
        quote = quote_fixture()
        quote.update(venue=venue, factory=FACTORIES[venue])
        if venue == "FUSIONX":
            quote.update(cases=quote["cases"] * 2, successfulSamples=16, failedSamples=16,
                         availableAtCapSamples=16, unavailableAtCapSamples=16)
        quotes.append(quote)
    first = {"blockNumber": BLOCK, "blockHash": BLOCK_HASH, "quotes": quotes}
    second = copy.deepcopy(first)
    second.update(blockNumber=BLOCK + 1, blockHash="0x" + "cd" * 32)
    for quote in second["quotes"]:
        quote.update(blockNumber=second["blockNumber"], blockHash=second["blockHash"])
    caps = {f"ADAPTER_{venue}_QUOTE_GAS": 300000 for venue in REPORT.VENUES}
    envs = dict(REPORT.LIMITS, **caps, ROUTER_MAX_QUOTE_GAS=300000)
    envs.update({f"ADAPTER_{venue}_FACTORY": address for venue, address in FACTORIES.items()})
    profile = {"network": {"chainId": 5000}, "envs": envs,
               "gasCalibration": {"report": "deploy-config/gas-calibration.json"}}
    evidence = {"sourceHashes": {"fixture": "hash"}, "schemaVersion": 1, "quoteGasCeiling": 20000000,
                "resources": REPORT.resource_measurements(resource_fixture()),
                "status": "sampled-not-universal", "chainId": 5000,
                "engineLimits": dict(REPORT.LIMITS), "recommendedEnvs": caps,
                "snapshots": [first, second]}
    return profile, evidence


class GasReportTest(unittest.TestCase):
    def run_profile_check(self, profile, evidence):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            report = root / profile["gasCalibration"]["report"]
            report.parent.mkdir(parents=True)
            report.write_text(json.dumps(evidence))
            output = io.StringIO()
            with patch.object(REPORT, "ROOT", root), patch.object(REPORT, "check_harness"), \
                    patch.object(REPORT, "source_hashes", return_value={"fixture": "hash"}), \
                    patch.object(REPORT.subprocess, "check_output", return_value=json.dumps(profile)), \
                    redirect_stdout(output):
                REPORT.check(SimpleNamespace(profile="profile.yaml"))
            return output.getvalue()

    def test_profile_operating_ceiling_is_enforced(self):
        profile, evidence = calibration_fixture()
        for venue in REPORT.VENUES:
            profile["envs"][f"ADAPTER_{venue}_QUOTE_GAS"] = 20000000
        profile["envs"]["ROUTER_MAX_QUOTE_GAS"] = 20000000
        self.assertIn("gas-config: PASS", self.run_profile_check(profile, evidence))
        mutations = {
            "Engine above ceiling": lambda p, e: p["envs"].update(ROUTER_MAX_QUOTE_GAS=20000001),
            "adapter above ceiling": lambda p, e: p["envs"].update(
                ADAPTER_AGNI_QUOTE_GAS=20000001, ROUTER_MAX_QUOTE_GAS=20000001),
            "adapter above Engine": lambda p, e: p["envs"].update(ADAPTER_AGNI_QUOTE_GAS=300001),
            "adapter below recommendation": lambda p, e: p["envs"].update(ADAPTER_AGNI_QUOTE_GAS=299999),
            "evidence ceiling changed": lambda p, e: e.update(quoteGasCeiling=20000001),
        }
        for name, mutate in mutations.items():
            with self.subTest(name=name):
                profile, evidence = calibration_fixture()
                mutate(profile, evidence)
                with self.assertRaises(ValueError):
                    self.run_profile_check(profile, evidence)

    def test_build_records_bounded_quote_budget(self):
        _, evidence = calibration_fixture()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            deployments = root / "deployments"
            deployments.mkdir()
            for snapshot in evidence["snapshots"]:
                block = snapshot["blockNumber"]
                metadata = {"number": hex(block), "hash": snapshot["blockHash"], "gasLimit": hex(1000000000)}
                (deployments / f"gas-block-{block}.json").write_text(json.dumps(metadata))
                for quote in snapshot["quotes"]:
                    (deployments / f"quote-gas-{block}-{quote['venue']}.json").write_text(json.dumps(quote))
            sources = root / "sources.json"
            sources.write_text(json.dumps({"fixture": "hash"}))
            resources = root / "resources.json"
            resources.write_text(json.dumps(resource_fixture()))
            output = root / "report.json"
            args = SimpleNamespace(sources=sources, resources=resources, output=output,
                                   blocks=[s["blockNumber"] for s in evidence["snapshots"]], foundry="1.8.5")
            with patch.object(REPORT, "ROOT", root), patch.object(REPORT, "check_harness"), \
                    patch.object(REPORT, "source_hashes", return_value={"fixture": "hash"}), \
                    redirect_stdout(io.StringIO()):
                REPORT.build(args)
            built = json.loads(output.read_text())
            self.assertEqual(built["quoteGasCeiling"], 20000000)
            self.assertEqual(built["recommendedEnvs"]["ROUTER_MAX_QUOTE_GAS"], 300000)
            self.assertNotIn("ROUTER_MAX_QUOTE_GAS", built["engineLimits"])
            self.assertIn("quotes exceeding that budget remain unavailable", built["scope"])
            self.assertEqual(built["snapshots"], [dict(s, blockGasLimit=1000000000) for s in evidence["snapshots"]])

    def test_profile_factories_match_all_sampled_venues(self):
        profile, evidence = calibration_fixture()
        self.assertIn("profile factories match sampled evidence", self.run_profile_check(profile, evidence))
        for venue in REPORT.VENUES:
            key = f"ADAPTER_{venue}_FACTORY"
            profile["envs"][key] = "0x" + profile["envs"][key][2:].upper()
            evidence["snapshots"][1]["quotes"][REPORT.VENUES.index(venue)]["factory"] = profile["envs"][key]
        self.assertIn("profile factories match sampled evidence", self.run_profile_check(profile, evidence))

    def test_placeholder_factories_are_explicitly_unbound(self):
        profile, evidence = calibration_fixture()
        for venue in REPORT.VENUES:
            profile["envs"][f"ADAPTER_{venue}_FACTORY"] = "REPLACE_ME"
        output = self.run_profile_check(profile, evidence)
        self.assertIn("deployment factories not yet bound", output)
        self.assertNotIn("profile factories match", output)
        for venue in REPORT.VENUES:
            self.assertIn(f"ADAPTER_{venue}_FACTORY", output)
        # Filled entries still require a match when other entries remain placeholders.
        profile["envs"]["ADAPTER_AGNI_FACTORY"] = "0x" + "fe" * 20
        with self.assertRaisesRegex(ValueError, "differs from sampled evidence; recalibrate: ADAPTER_AGNI_FACTORY"):
            self.run_profile_check(profile, evidence)

    def test_changed_or_missing_profile_factory_rejected_for_each_venue(self):
        for venue in REPORT.VENUES:
            key = f"ADAPTER_{venue}_FACTORY"
            for missing in (False, True):
                with self.subTest(venue=venue, missing=missing):
                    profile, evidence = calibration_fixture()
                    if missing:
                        del profile["envs"][key]
                    else:
                        profile["envs"][key] = "0x" + "fe" * 20
                    with self.assertRaisesRegex(ValueError, key):
                        self.run_profile_check(profile, evidence)

    def test_invalid_profile_factory_rejected(self):
        for value in (None, "", " REPLACE_ME", "replace_me", "0x" + "00" * 20,
                      "0x1234", "0x" + "gg" * 20, 1, False):
            with self.subTest(value=value):
                profile, evidence = calibration_fixture()
                profile["envs"]["ADAPTER_AGNI_FACTORY"] = value
                with self.assertRaisesRegex(ValueError, "invalid factory address: ADAPTER_AGNI_FACTORY"):
                    self.run_profile_check(profile, evidence)

    def test_invalid_or_inconsistent_sampled_factory_rejected(self):
        mutations = {
            "missing": lambda q: q.pop("factory"),
            "invalid": lambda q: q.update(factory="REPLACE_ME"),
            "zero": lambda q: q.update(factory="0x" + "00" * 20),
            "different snapshot": lambda q: q.update(factory="0x" + "fe" * 20),
        }
        for name, mutate in mutations.items():
            with self.subTest(name=name):
                profile, evidence = calibration_fixture()
                mutate(evidence["snapshots"][1]["quotes"][0])
                with self.assertRaisesRegex(ValueError, "factory"):
                    self.run_profile_check(profile, evidence)

    def test_complete_resource_fixture(self):
        fixture = resource_fixture()
        values = REPORT.resource_measurements(fixture)
        self.assertEqual(len(next(iter(fixture.values()))["test_results"]), 16)
        self.assertEqual(len(values), 17)
        self.assertEqual(set(values), REPORT.RESOURCE_KEYS)
        self.assertEqual(values["execute_fixed_1_tokens_2"], 123456)
        self.assertEqual(values["check_balances_tokens_2_slots_48_cold_storage_estimate"], 100000)

    def test_missing_failed_skipped_or_duplicate_resource_rejected(self):
        def tests(data):
            return next(iter(data.values()))["test_results"]

        mutations = {
            "missing test": lambda d: tests(d).pop(next(iter(tests(d)))),
            "failed test": lambda d: next(iter(tests(d).values())).update(status="Failure"),
            "skipped test": lambda d: next(iter(tests(d).values())).update(status="Skipped"),
            "missing metric": lambda d: next(iter(tests(d).values()))["decoded_logs"].clear(),
            "duplicate metric": lambda d: next(iter(tests(d).values()))["decoded_logs"].append(
                "execute_fixed_1_tokens_2: 999999"),
            "zero gas": lambda d: next(iter(tests(d).values())).update(
                decoded_logs=["execute_fixed_1_tokens_2: 0"]),
            "unexpected metric": lambda d: next(iter(tests(d).values()))["decoded_logs"].append(
                "execute_unknown: 123"),
        }
        for name, mutate in mutations.items():
            with self.subTest(name=name):
                data = resource_fixture()
                mutate(data)
                with self.assertRaises(ValueError):
                    REPORT.resource_measurements(data)

    def test_valid_quote_success_and_semantic_failure_samples(self):
        report = quote_fixture()
        REPORT.validate_quote(report, BLOCK, BLOCK_HASH.upper())
        self.assertEqual(report["suggestedQuoteGas"], 300000)
        report["cases"][0].update(amountIn=str(10**24), amountOut=str(10**23))
        REPORT.validate_quote(report, BLOCK, BLOCK_HASH)
        fusion = copy.deepcopy(report)
        fusion.update(venue="FUSIONX", cases=fusion["cases"] * 2, successfulSamples=16, failedSamples=16,
                         availableAtCapSamples=16, unavailableAtCapSamples=16)
        REPORT.validate_quote(fusion, BLOCK, BLOCK_HASH)

    def test_gas_limited_quote_classification_and_budget(self):
        report = quote_fixture()
        report["cases"][8].update(gasLimited=True, gasUsed=30000500, returnSelector="0x00000000",
                                  cappedGasUsed=20000500, cappedReturnSelector="0x00000000")
        report.update(gasLimitedSamples=1, suggestedQuoteGas=20000000)
        REPORT.validate_quote(report, BLOCK, BLOCK_HASH)
        self.assertEqual(report["maxRevertGas"], 200000)
        # Caller overhead may make measured gas slightly greater than the forwarded budget.
        self.assertGreater(report["cases"][8]["cappedGasUsed"], report["suggestedQuoteGas"])
        report["cases"][8]["gasUsed"] = 28500000
        REPORT.validate_quote(report, BLOCK, BLOCK_HASH)
        mutations = {
            "below threshold": lambda d: d["cases"][8].update(gasUsed=28499999),
            "nonempty rejection": lambda d: d["cases"][8].update(returnSelector="0x08c379a0"),
            "gas-limited included in semantic maximum": lambda d: d.update(maxRevertGas=28500000),
            "gas-limited count forged": lambda d: d.update(gasLimitedSamples=0),
            "gas-limited quote not verified": lambda d: d["cases"][8].update(jitBaselineVerified=False),
            "budget below required ceiling": lambda d: d.update(suggestedQuoteGas=19950000),
            "budget above ceiling": lambda d: d.update(suggestedQuoteGas=20050000),
        }
        for name, mutate in mutations.items():
            with self.subTest(name=name):
                changed = copy.deepcopy(report)
                mutate(changed)
                with self.assertRaises(ValueError):
                    REPORT.validate_quote(changed, BLOCK, BLOCK_HASH)

    def test_headroom_clamps_to_ceiling_and_diagnostic_success_can_be_unavailable(self):
        report = quote_fixture()
        report["cases"][0].update(gasUsed=25000000, cappedSuccess=False, cappedGasUsed=20000500)
        report.update(maxSuccessGas=25000000, suggestedQuoteGas=20000000,
                      availableAtCapSamples=7, unavailableAtCapSamples=9)
        REPORT.validate_quote(report, BLOCK, BLOCK_HASH)
        # The same ceiling applies when an expensive semantic rejection dominates the samples.
        semantic = quote_fixture()
        semantic["cases"][8]["gasUsed"] = 17000000
        semantic.update(maxRevertGas=17000000, suggestedQuoteGas=20000000)
        REPORT.validate_quote(semantic, BLOCK, BLOCK_HASH)
        for budget in (19950000, 21300000):
            with self.subTest(budget=budget):
                semantic["suggestedQuoteGas"] = budget
                with self.assertRaisesRegex(ValueError, "budget calculation mismatch"):
                    REPORT.validate_quote(semantic, BLOCK, BLOCK_HASH)

    def test_capped_success_requires_diagnostic_success(self):
        report = quote_fixture()
        report["cases"][8].update(cappedSuccess=True, cappedReturnSelector="0x00000000")
        report.update(availableAtCapSamples=9, unavailableAtCapSamples=7)
        with self.assertRaisesRegex(ValueError, "capped success requires diagnostic success"):
            REPORT.validate_quote(report, BLOCK, BLOCK_HASH)

    def test_invalid_quote_evidence_rejected(self):
        mutations = {
            "wrong block": lambda d: d.update(blockNumber=BLOCK + 1),
            "wrong hash": lambda d: d.update(blockHash="0x" + "cd" * 32),
            "wrong chain": lambda d: d.update(chainId=5003),
            "unknown venue": lambda d: d.update(venue="UNKNOWN"),
            "forged successes": lambda d: d.update(successfulSamples=9),
            "forged failures": lambda d: d.update(failedSamples=7),
            "forged gas-limited count": lambda d: d.update(gasLimitedSamples=1),
            "forged capped available count": lambda d: d.update(availableAtCapSamples=9),
            "forged capped unavailable count": lambda d: d.update(unavailableAtCapSamples=9),
            "bool sample count": lambda d: d.update(gasLimitedSamples=False),
            "nonstandard probe budget": lambda d: d.update(probeGas=1000000),
            "nonstandard ceiling": lambda d: d.update(quoteGasCeiling=20000001),
            "false gas-limited success": lambda d: d["cases"][0].update(gasLimited=True),
            "bool gas-limited field": lambda d: d["cases"][0].update(gasLimited=0),
            "bool capped field": lambda d: d["cases"][0].update(cappedSuccess=1),
            "zero capped gas": lambda d: d["cases"][0].update(cappedGasUsed=0),
            "bool capped gas": lambda d: d["cases"][0].update(cappedGasUsed=True),
            "invalid diagnostic selector": lambda d: d["cases"][8].update(returnSelector="0x123"),
            "invalid capped selector": lambda d: d["cases"][8].update(cappedReturnSelector="0x123"),
            "missing sample": lambda d: d["cases"].pop(),
            "jit not verified": lambda d: d["cases"][0].update(jitBaselineVerified=False),
            "failed jit not verified": lambda d: d["cases"][8].update(jitBaselineVerified=False),
            "zero output success": lambda d: d["cases"][0].update(amountOut=0),
            "zero gas": lambda d: d["cases"][0].update(gasUsed=0),
            "bool gas": lambda d: d["cases"][0].update(gasUsed=True),
            "lossy float input": lambda d: d["cases"][0].update(amountIn=1e24),
            "overflow input": lambda d: d["cases"][0].update(amountIn=str(2**256)),
            "zero input": lambda d: d["cases"][0].update(amountIn=0),
            "forged maximum": lambda d: d.update(maxSuccessGas=100001),
            "incorrect budget": lambda d: d.update(suggestedQuoteGas=299999),
            "overstated budget": lambda d: d.update(suggestedQuoteGas=350000),
            "ambiguous empty revert": lambda d: d["cases"][8].update(returnSelector="0x00000000"),
            # Keep maxima/headroom consistent, so rejection specifically tests gas exhaustion.
            "possible out of gas": lambda d: d.update(retryGas=210000),
        }
        for name, mutate in mutations.items():
            with self.subTest(name=name):
                report = quote_fixture()
                mutate(report)
                with self.assertRaises(ValueError):
                    REPORT.validate_quote(report, BLOCK, BLOCK_HASH)

    def test_harness_body_drift_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            engine = root / "src/engine/RouterEngine.sol"
            harness = root / "test/engine/ResourceGas.t.sol"
            engine.parent.mkdir(parents=True)
            harness.parent.mkdir(parents=True)
            engine.write_text("function _checkBalances() private { if (true) { work(); } }")
            harness.write_text("function _checkBalances() private {\nif(true){work();}\n}")
            with patch.object(REPORT, "ROOT", root):
                REPORT.check_harness()
                harness.write_text("function _checkBalances() private { if(true){otherWork();} }")
                with self.assertRaisesRegex(ValueError, "harness drifted"):
                    REPORT.check_harness()

    def test_source_hashes_skip_only_uncalibrated_adapter_sources(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ("foundry.toml", "foundry.lock", "remappings.txt", "test/adapter/MantleQuoteGasFork.t.sol",
                         "test/adapter/AdapterTestBase.sol", "test/engine/ResourceGas.t.sol",
                         "src/adapter/V3Adapter.sol", "src/adapter/interfaces/IV3.sol",
                         "src/adapter/MantlePropAmmAdapter.sol", "src/adapter/interfaces/IMantlePropAmm.sol"):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(name)
            for name in ("src/engine", "src/router", "src/interfaces", "test/helpers", "lib/forge-std/src",
                         "lib/openzeppelin-contracts/contracts", "lib/openzeppelin-contracts-upgradeable/contracts"):
                (root / name).mkdir(parents=True, exist_ok=True)
            with patch.object(REPORT, "ROOT", root):
                before = REPORT.source_hashes()
                (root / "src/adapter/MantlePropAmmAdapter.sol").write_text("edited")
                (root / "src/adapter/interfaces/IMantlePropAmm.sol").write_text("edited")
                unchanged = REPORT.source_hashes()
                (root / "src/adapter/NewVenue.sol").write_text("new")
                added = REPORT.source_hashes()
        self.assertNotIn("src/adapter/MantlePropAmmAdapter.sol", before)
        self.assertNotIn("src/adapter/interfaces/IMantlePropAmm.sol", before)
        self.assertIn("src/adapter/V3Adapter.sol", before)
        self.assertIn("src/adapter/interfaces/IV3.sol", before)
        self.assertEqual(unchanged, before)
        self.assertIn("src/adapter/NewVenue.sol", added)
        self.assertNotEqual(added, before)


if __name__ == "__main__":
    unittest.main(verbosity=2)
