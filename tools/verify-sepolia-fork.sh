#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"
readonly SUITE_PATH=test/adapter/MantleSepoliaPropAmmFork.t.sol
readonly SUITE="$SUITE_PATH:MantleSepoliaPropAmmForkTest"
readonly EXPECTED_TESTS=6
fail() { printf 'sepolia-fork: %s\n' "$1" >&2; exit 1; }
# shellcheck source=tools/deploy/config.sh
source "$REPO_ROOT/tools/deploy/config.sh"
# The same isolation as task CheckFork: no inherited FOUNDRY_*, DAPP_* or ETH_* setting can change the
# bytecode being verified, and Forge would load a project .env, so refuse one before calling it.
_clear_tool_control_environment
_clear_profile_script_environment
unset RPC_URL DEPLOY_RPC_URL
_reject_project_dotenv "$REPO_ROOT"
for tool in forge jq; do
  command -v "$tool" >/dev/null || fail "missing required tool: $tool"
done

# Read-only RPC into a local fork EVM; nothing is broadcast. SEPOLIA_RPC_URL may select an archive endpoint.
export PROPAMM_FORK=true
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
forge_code=0
forge test --offline --threads 1 --json --match-path "$SUITE_PATH" >"$scratch/forge.json" || forge_code=$?
jq -r --arg suite "$SUITE" '.[$suite].test_results // {} | to_entries[] | "[\(.value.status)] \(.key)"' \
  "$scratch/forge.json" 2>/dev/null || true
[[ "$forge_code" == 0 ]] || fail "Forge exited with status $forge_code"
# Forge exits 0 when no test is selected, so require every suite test to have run and succeeded.
jq -e --arg suite "$SUITE" --argjson count "$EXPECTED_TESTS" \
  '.[$suite].test_results | type == "object" and length == $count and all(.[]; .status == "Success")' \
  "$scratch/forge.json" >/dev/null 2>&1 || fail "expected $EXPECTED_TESTS successful tests in $SUITE"
printf 'Sepolia PropAMM fork checks passed. No transaction was broadcast.\n'
