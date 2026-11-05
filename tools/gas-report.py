#!/usr/bin/env python3
"""Assemble sampled gas evidence, or check the reviewed mainnet profile without RPC."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VENUES = ("MOE_CLASSIC", "MOE_LB", "AGNI", "FLUXION", "OKU", "FUSIONX")
QUOTE_GAS_CEILING = 20_000_000
# Adapter sources that belong to no calibrated venue. The gas evidence covers only the venues it
# measured; a source leaves this set, and the evidence is regenerated, when its venue is calibrated.
UNCALIBRATED_SOURCES = frozenset({
    "src/adapter/MantlePropAmmAdapter.sol",
    "src/adapter/interfaces/IMantlePropAmm.sol",
})
RESOURCE_KEYS = {
    "execute_fixed_1_tokens_2", "execute_fixed_8_tokens_9", "execute_fixed_32_tokens_33",
    "execute_fixed_1_bytes_65536", "execute_jit_1_quotes_9_static",
    "execute_jit_1_quotes_9_sandbox", "execute_jit_32_quotes_288_sandbox",
    "execute_jit_32_tokens_33_bytes_65536", "execute_jit_1_quotes_9_burn_1980000",
    "execute_split_4_merge_4", "execute_split_merge_32_slots_48",
} | {f"check_balances_tokens_{tokens}_slots_{slots}_{kind}_estimate"
     for tokens, slots in ((2, 2), (33, 33), (2, 48)) for kind in ("cold_storage", "warm")}
LIMITS = {"ROUTER_MAX_INSTRUCTIONS": 32, "ROUTER_MAX_JIT_CANDIDATES": 8,
          "ROUTER_MAX_MERGE_INPUTS": 4, "ROUTER_MAX_ROUTE_BYTES": 65536,
          "ROUTER_QUOTE_GAS_RESERVE": 50000}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def function_body(path):
    source = path.read_text()
    start = source.index("function _checkBalances(")
    start = source.index("{", start)
    depth = 1
    end = start + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return re.sub(r"\s+", "", source[start:end])


def check_harness():
    require(function_body(ROOT / "src/engine/RouterEngine.sol") ==
            function_body(ROOT / "test/engine/ResourceGas.t.sol"),
            "balance-check harness drifted from production implementation")


def source_hashes():
    paths = {ROOT / "foundry.toml", ROOT / "foundry.lock", ROOT / "remappings.txt", ROOT / "test/adapter/MantleQuoteGasFork.t.sol",
             ROOT / "test/adapter/AdapterTestBase.sol", ROOT / "test/engine/ResourceGas.t.sol"}
    for directory in ("src/adapter", "src/engine", "src/router", "src/interfaces", "test/helpers"):
        paths.update((ROOT / directory).rglob("*.sol"))
    hashes = {}
    for path in sorted(paths):
        name = str(path.relative_to(ROOT))
        if name not in UNCALIBRATED_SOURCES:
            hashes[name] = hashlib.sha256(path.read_bytes()).hexdigest()
    for directory in ("lib/forge-std/src", "lib/openzeppelin-contracts/contracts",
                      "lib/openzeppelin-contracts-upgradeable/contracts"):
        digest = hashlib.sha256()
        for path in sorted((ROOT / directory).rglob("*.sol")):
            digest.update(str(path.relative_to(ROOT)).encode() + b"\0" + path.read_bytes() + b"\0")
        hashes[directory] = digest.hexdigest()
    return hashes


def resource_measurements(data):
    suites = data.values()
    results = [r for s in suites for r in s["test_results"].values()]
    require(len(results) == 16 and all(r["status"] == "Success" for r in results),
            "resource measurements missing, failed, or skipped")
    values = {}
    for result in results:
        for line in result.get("decoded_logs", []):
            match = re.fullmatch(r"((?:execute_|check_balances_)[a-z0-9_]+): ([0-9]+)", line)
            if match:
                require(match[1] not in values, "duplicate resource measurement")
                values[match[1]] = int(match[2])
    require(set(values) == RESOURCE_KEYS and all(type(v) is int and v > 0 for v in values.values()), "resource gas logs missing")
    return values


def positive_amount(value):
    # Foundry serializes large uint256 values as decimal strings to avoid JSON precision loss.
    return (type(value) is int and value > 0 or
            type(value) is str and re.fullmatch(r"[1-9][0-9]*", value) is not None) and int(value) < 2**256


def validate_quote(report, block, block_hash):
    require(report["chainId"] == 5000 and report["blockNumber"] == block and
            report["blockHash"].lower() == block_hash.lower(), "quote snapshot mismatch")
    counts = ("successfulSamples", "failedSamples", "gasLimitedSamples",
              "availableAtCapSamples", "unavailableAtCapSamples")
    require(all(type(report[key]) is int and report[key] >= 0 for key in counts), "invalid quote sample totals")
    require(report["venue"] in VENUES and report["successfulSamples"] > 0, "venue has no successful samples")
    require(type(report["quoteGasCeiling"]) is int and report["quoteGasCeiling"] == QUOTE_GAS_CEILING and
            type(report["probeGas"]) is int and report["probeGas"] == 2_000_000 and
            type(report["retryGas"]) is int and report["retryGas"] == 30_000_000,
            "unsupported quote measurement budgets")
    cases = report["cases"]
    require(len(cases) == (32 if report["venue"] == "FUSIONX" else 16), "quote sample count mismatch")
    require(all(type(c["success"]) is bool and type(c["gasLimited"]) is bool and
                type(c["cappedSuccess"]) is bool and type(c["jitBaselineVerified"]) is bool and
                type(c["gasUsed"]) is int and c["gasUsed"] > 0 and
                type(c["cappedGasUsed"]) is int and c["cappedGasUsed"] > 0 and
                all(type(c[key]) is str and re.fullmatch(r"0x[0-9a-fA-F]{8}", c[key]) is not None
                    for key in ("returnSelector", "cappedReturnSelector")) and
                positive_amount(c["amountIn"]) and
                (not c["success"] or positive_amount(c["amountOut"]))
                for c in cases), "invalid quote sample fields")
    require(sum(c["success"] for c in cases) == report["successfulSamples"] and
            sum(not c["success"] for c in cases) == report["failedSamples"] and
            sum(c["gasLimited"] for c in cases) == report["gasLimitedSamples"] and
            sum(c["cappedSuccess"] for c in cases) == report["availableAtCapSamples"] and
            sum(not c["cappedSuccess"] for c in cases) == report["unavailableAtCapSamples"],
            "invalid success/failure or capped-availability totals")
    require(all(c["jitBaselineVerified"] for c in cases), "sample did not pass bounded Engine JIT verification")
    require(all(not c["cappedSuccess"] or c["success"] for c in cases),
            "capped success requires diagnostic success")
    threshold = report["retryGas"] * 95 // 100
    for case in cases:
        if case["gasLimited"]:
            require(not case["success"] and case["returnSelector"] == "0x00000000" and
                    case["gasUsed"] >= threshold, "invalid gas-limited quote classification")
        elif not case["success"]:
            require(case["returnSelector"] != "0x00000000" and case["gasUsed"] < threshold,
                    "ambiguous diagnostic failure; not a semantic quote rejection")
    success = max((c["gasUsed"] for c in cases if c["success"]), default=0)
    rejected = max((c["gasUsed"] for c in cases if not c["success"] and not c["gasLimited"]), default=0)
    require(success == report["maxSuccessGas"] and rejected == report["maxRevertGas"], "invalid quote maxima")
    # Diagnostic headroom suggests a bounded operating budget; expensive quotes may remain unavailable.
    headroom = ((max(success, rejected) * 125 // 100 + 50000 + 49999) // 50000) * 50000
    budget = QUOTE_GAS_CEILING if report["gasLimitedSamples"] else min(headroom, QUOTE_GAS_CEILING)
    require(type(report["suggestedQuoteGas"]) is int and report["suggestedQuoteGas"] == budget,
            "bounded quote budget calculation mismatch")


def factory_address(value, label):
    require(type(value) is str and re.fullmatch(r"0x[0-9a-fA-F]{40}", value) is not None and
            int(value, 16) != 0, "invalid factory address: " + label)
    return value.lower()


def sampled_factories(snapshots):
    factories = {}
    for venue in VENUES:
        addresses = {factory_address(q.get("factory"), "sampled " + venue)
                     for snapshot in snapshots for q in snapshot["quotes"] if q["venue"] == venue}
        require(len(addresses) == 1, "sampled factory missing or inconsistent across snapshots: " + venue)
        factories[venue] = addresses.pop()
    return factories


def build(args):
    check_harness()
    require(json.loads(Path(args.sources).read_text()) == source_hashes(), "sources changed during calibration")
    snapshots = []
    for block in args.blocks:
        metadata = json.loads((ROOT / f"deployments/gas-block-{block}.json").read_text())
        require(int(metadata["number"], 16) == block, "RPC snapshot number mismatch")
        reports = []
        for venue in VENUES:
            report = json.loads((ROOT / f"deployments/quote-gas-{block}-{venue}.json").read_text())
            require(report["venue"] == venue, "unexpected venue report")
            validate_quote(report, block, metadata["hash"])
            reports.append(report)
        snapshots.append({"blockNumber": block, "blockHash": metadata["hash"],
                          "blockGasLimit": int(metadata["gasLimit"], 16), "quotes": reports})
    require(snapshots, "no fork snapshots")
    sampled_factories(snapshots)
    caps = {f"ADAPTER_{v}_QUOTE_GAS": max(q["suggestedQuoteGas"] for s in snapshots
            for q in s["quotes"] if q["venue"] == v) for v in VENUES}
    output = {"schemaVersion": 1, "status": "sampled-not-universal", "chainId": 5000,
              "compiler": "solc 0.8.28, viaIR, optimizer 200, Prague", "foundry": args.foundry,
              "quoteMatrixHarnessGasLimit": 10000000000, "quoteGasCeiling": QUOTE_GAS_CEILING,
              "scope": "Pinned sampled pools and amounts under a bounded per-quote operating budget; quotes exceeding that budget remain unavailable. EVM execution gas, not Mantle gas fees or every possible route.",
              "resourceScope": "Synthetic production Engine calls exclude Router, funding, calldata/intrinsic gas and real DEX traversal. Balance harness measures cold storage versus warm storage with warm mock accounts; not an exact compiled internal-function gas bound.",
              "sourceHashes": source_hashes(), "engineLimits": LIMITS,
              "recommendedEnvs": dict(caps, ROUTER_MAX_QUOTE_GAS=max(caps.values())),
              "resources": resource_measurements(json.loads(Path(args.resources).read_text())),
              "snapshots": snapshots}
    Path(args.output).write_text(json.dumps(output, indent=2) + "\n")
    print(json.dumps(output["recommendedEnvs"], indent=2))


def check(args):
    check_harness()
    profile = json.loads(subprocess.check_output(["yq", "-o=json", ".", str(ROOT / args.profile)], text=True))
    evidence_path = (ROOT / profile["gasCalibration"]["report"]).resolve()
    require(evidence_path.is_relative_to(ROOT / "deploy-config"), "gas evidence must be under deploy-config")
    evidence = json.loads(evidence_path.read_text())
    require(evidence["sourceHashes"] == source_hashes(), "gas evidence source hashes changed; recalibrate")
    require(evidence["schemaVersion"] == 1, "unsupported gas evidence schema")
    require(type(evidence["quoteGasCeiling"]) is int and evidence["quoteGasCeiling"] == QUOTE_GAS_CEILING,
            "unsupported quote gas ceiling")
    require(set(evidence["resources"]) == RESOURCE_KEYS and
            all(type(v) is int and v > 0 for v in evidence["resources"].values()), "invalid resource evidence")
    require(evidence["status"] == "sampled-not-universal" and evidence["chainId"] == profile["network"]["chainId"],
            "gas evidence scope or chain mismatch")
    for snapshot in evidence["snapshots"]:
        require({q["venue"] for q in snapshot["quotes"]} == set(VENUES), "missing calibrated venue")
        for q in snapshot["quotes"]:
            validate_quote(q, snapshot["blockNumber"], snapshot["blockHash"])
    envs = profile["envs"]
    for key, value in LIMITS.items():
        require(int(envs[key]) == value == evidence["engineLimits"][key], "unmeasured Engine resource limit: " + key)
    require(evidence["snapshots"], "missing fork evidence")
    factories = sampled_factories(evidence["snapshots"])
    unbound = []
    for venue in VENUES:
        factory_key = f"ADAPTER_{venue}_FACTORY"
        factory = envs.get(factory_key)
        if factory == "REPLACE_ME":
            unbound.append(factory_key)
        else:
            require(factory_address(factory, factory_key) == factories[venue],
                    "profile factory differs from sampled evidence; recalibrate: " + factory_key)
        key = f"ADAPTER_{venue}_QUOTE_GAS"
        observed = max(q["suggestedQuoteGas"] for s in evidence["snapshots"] for q in s["quotes"] if q["venue"] == venue)
        require(observed == evidence["recommendedEnvs"][key], "invalid recommended quote budget")
        require(observed <= int(envs[key]) <= int(envs["ROUTER_MAX_QUOTE_GAS"]) <= QUOTE_GAS_CEILING,
                "profile quote budget below evidence, above Engine cap, or above operating ceiling: " + key)
    factory_status = ("deployment factories not yet bound: " + ", ".join(unbound) if unbound else
                      "profile factories match sampled evidence")
    print(f"gas-config: PASS (sampled scope only; {factory_status})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="mode", required=True)
    assemble = commands.add_parser("build")
    assemble.add_argument("--resources", required=True)
    assemble.add_argument("--sources", required=True)
    assemble.add_argument("--blocks", type=int, nargs="+", required=True)
    assemble.add_argument("--foundry", required=True)
    assemble.add_argument("--output", default="deployments/gas-calibration.json")
    verify = commands.add_parser("check")
    verify.add_argument("--profile", default="deploy-config/mantle-mainnet/default.yaml")
    commands.add_parser("harness")
    commands.add_parser("sources")
    args = parser.parse_args()
    try:
        if args.mode == "build":
            build(args)
        elif args.mode == "check":
            check(args)
        elif args.mode == "sources":
            print(json.dumps(source_hashes(), sort_keys=True))
        else:
            check_harness()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"gas-report: {error}\n")


if __name__ == "__main__":
    main()
