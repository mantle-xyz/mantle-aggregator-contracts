#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"
# Use the same compiler/RPC/signer isolation as deployment tasks. --offline only controls
# compiler downloads, so inherited Foundry settings such as fork URLs are scrubbed, and a project
# .env, which Forge would load automatically, stops acceptance before the first Forge call.
# shellcheck source=tools/deploy/config.sh
source "$REPO_ROOT/tools/deploy/config.sh"
_clear_tool_control_environment
_clear_profile_script_environment
_reject_project_dotenv "$REPO_ROOT"
for tool in forge cast task yq jq git shellcheck python3; do
  command -v "$tool" >/dev/null || { printf 'Missing required tool: %s\n' "$tool" >&2; exit 1; }
done
# This acceptance entry point never enables RPC-backed fork tests or real broadcasting.
# Wallet-mode regressions run in their own processes below.
# Explicit zeros keep the fork suites and the external-wallet tests disabled whatever the calling
# shell exported.
export ADAPTER_FORK=0 SWAP_FORK=0 RUN_EXTERNAL_WALLET_TEST=0
unset CONTRACT_SIZE_ARTIFACT_ROOT CONTRACT_SIZE_SKIP_BUILD INTERFACE_ABI_SKIP_BUILD
forge fmt --check
shellcheck tools/*.sh tools/deploy/*.sh test/tools/*.sh
# Disable dynamic linking so per-test processes reuse the same compiled artifacts.
# vm.setEnv and fixture files are process-wide. Run each discovered test in a separate
# process; --threads 1 alone does not prevent nested work from interleaving these fixtures.
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
forge test --offline --no-dynamic-test-linking --threads 1 --no-match-path 'test/**/Mantle*Fork*.t.sol' --list --json >"$scratch/inventory.json"
jq -er '
  def valid_name: type == "string" and length > 0 and (test("[\\t\\r\\n]") | not);
  if type != "object" then error("invalid test inventory") else to_entries[] end
  | .key as $path
  | if ($path | valid_name) and ($path | test("^test/(.*/)?Mantle[^/]*Fork[^/]*[.]t[.]sol$") | not)
    and (.value | type == "object")
    then .value | to_entries[] else error("invalid test source") end
  | .key as $contract
  | if ($contract | valid_name) and (.value | type == "array")
    then .value[] else error("invalid test contract") end
  | if valid_name then [$path, $contract, .] | @tsv else error("invalid test name") end
' "$scratch/inventory.json" | LC_ALL=C sort -u >"$scratch/tests.tsv"
if [[ ! -s "$scratch/tests.tsv" ]]; then
  printf 'No local Solidity tests found.\n' >&2
  exit 1
fi
escape_regex() { printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'; }
while IFS=$'\t' read -r test_path test_contract test_name; do
  contract_pattern="^$(escape_regex "$test_contract")$"
  case "$test_name" in
    *'('*) test_pattern="^$(escape_regex "$test_name")$" ;;
    *) test_pattern="^$(escape_regex "$test_name")\\(" ;;
  esac
  if ! forge test --offline --no-dynamic-test-linking --threads 1 --json --match-path "$test_path" \
    --match-contract "$contract_pattern" --match-test "$test_pattern" >"$scratch/result.json"; then
    cat "$scratch/result.json"
    exit 1
  fi
  status="$(jq -er '[.[].test_results[]] | select(length == 1) | .[0].status' "$scratch/result.json")" || {
    printf 'Expected exactly one result for %s:%s:%s\n' "$test_path" "$test_contract" "$test_name" >&2
    cat "$scratch/result.json" >&2
    exit 1
  }
  case "$status:$test_path:$test_name" in
    Success:*) printf '[PASS] %s:%s:%s\n' "$test_path" "$test_contract" "$test_name" ;;
    Skipped:test/unit/ScriptBroadcast.t.sol:testSignerResolutionAndBroadcastModes|Skipped:test/integration/DeploymentScripts.t.sol:test_externalWalletModeDeploysFromTheConfiguredSender)
      printf '[SKIP] %s (covered by the dedicated wallet process)\n' "$test_name" ;;
    *) printf 'Unexpected test status: %s:%s:%s\n' "$status" "$test_path" "$test_name" >&2; exit 1 ;;
  esac
done <"$scratch/tests.tsv"
bash test/tools/script-broadcast.sh
bash tools/build-release-artifacts.sh
# These two gates consume the fresh AST-bearing production build above. Run them before
# storage inspection, which may rebuild artifacts with a different output selection.
CONTRACT_SIZE_SKIP_BUILD=1 bash tools/check-contract-sizes.sh
INTERFACE_ABI_SKIP_BUILD=1 bash tools/check-interface-abi.sh
bash tools/check-dependency-locks.sh
python3 tools/gas-report.py check
python3 test/tools/gas-report.py
python3 test/tools/e2e.py
python3 test/tools/live-e2e.py
python3 test/tools/adapter-revision.py
python3 test/tools/coverage.py
bash tools/check-storage-layout.sh
for suite in release-artifacts contract-sizes dependency-locks storage-layout interface-abi deployment-config local-acceptance mantle-fork; do
  bash "test/tools/$suite.sh"
done
printf 'Local acceptance checks passed. No network deployment or fork test was performed.\n'
