#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly REPO_ROOT
cd "$REPO_ROOT"

readonly ARTIFACT_ROOT="out-production"

command -v forge >/dev/null || { echo "release-artifact gate: forge is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "release-artifact gate: jq is required" >&2; exit 1; }

# --force clears out-production and cache-production first, so every artifact checked below comes
# from this build and nothing left by an earlier configuration reaches a release.
FOUNDRY_PROFILE=production forge build --offline --force

expect_setting() {
  local artifact="$1"
  local contract="$2"
  local label="$3"
  local path="$4"
  local expected="$5"
  local actual

  actual="$(jq -cS "$path" "$artifact")" || {
    echo "release-artifact gate: unreadable production artifact $artifact" >&2
    exit 1
  }
  [[ "$actual" == "$expected" ]] || {
    echo "release-artifact gate: $contract $label is $actual, expected $expected" >&2
    exit 1
  }
}

check_release_artifact() {
  local source="$1"
  local contract="$2"
  local artifact="$ARTIFACT_ROOT/${source##*/}/$contract.json"
  local sibling

  [[ -s "$artifact" ]] || {
    echo "release-artifact gate: missing production artifact $artifact" >&2
    exit 1
  }
  # Once a source compiles under a second compiler profile, Foundry writes Contract.<profile>.json
  # next to Contract.json, and a consumer of the plain name can silently read the wrong pipeline.
  for sibling in "${artifact%.json}".*.json; do
    [[ -e "$sibling" ]] || continue
    echo "release-artifact gate: $contract has a profile-suffixed artifact $sibling" >&2
    exit 1
  done

  # The reviewed production pipeline from foundry.toml, as recorded by solc in the artifact itself.
  expect_setting "$artifact" "$contract" "compilation target" \
    '.metadata.settings.compilationTarget' "{\"$source\":\"$contract\"}"
  expect_setting "$artifact" "$contract" "compiler" '.metadata.compiler.version' '"0.8.28+commit.7893614a"'
  expect_setting "$artifact" "$contract" "optimizer" '.metadata.settings.optimizer' '{"enabled":true,"runs":200}'
  expect_setting "$artifact" "$contract" "via-IR" '.metadata.settings.viaIR // false' 'true'
  expect_setting "$artifact" "$contract" "EVM version" '.metadata.settings.evmVersion' '"prague"'
  expect_setting "$artifact" "$contract" "bytecode metadata" \
    '.metadata.settings.metadata' '{"appendCBOR":false,"bytecodeHash":"none"}'

  echo "release-artifact gate: $contract OK ($artifact)"
}

# Exact production source/contract pairs, as in tools/check-contract-sizes.sh. Add every new
# production contract to both.
check_release_artifact src/MantleAggregator.sol MantleAggregator

check_release_artifact src/router/AggregatorRouter.sol AggregatorRouter
check_release_artifact src/engine/RouterEngine.sol RouterEngine

check_release_artifact src/adapter/AdapterRegistry.sol AdapterRegistry
check_release_artifact src/adapter/MoeClassicAdapter.sol MoeClassicExecutor
check_release_artifact src/adapter/MoeClassicAdapter.sol MoeClassicQuoter
check_release_artifact src/adapter/MoeLBAdapter.sol MoeLBExecutor
check_release_artifact src/adapter/MoeLBAdapter.sol MoeLBQuoter
check_release_artifact src/adapter/V3Adapter.sol V3Executor
check_release_artifact src/adapter/V3Adapter.sol V3Quoter

echo "Release compiler artifact pipelines verified"
