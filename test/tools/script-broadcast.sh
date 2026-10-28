#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$REPO_ROOT"

# Keep wallet-mode environment changes in dedicated single-threaded processes so they
# cannot contaminate normal tests or inherit another test suite's signer configuration.
unset BROADCAST_MODE BROADCAST_SENDER DEPLOYER_PRIVATE_KEY ADAPTER_MANTLE_PROPAMM_VENUE ENGINE_SWITCH_CHECK_FILE ENGINE_MANIFEST

# The selected tests skip themselves without RUN_EXTERNAL_WALLET_TEST, and a skipped test still
# exits 0. Every selected test must therefore report Success, and at least one must have run.
run_wallet_mode_tests() {
  local match_path="$1" match_test="$2" json
  if ! json="$(RUN_EXTERNAL_WALLET_TEST=1 forge test --offline --threads 1 --json \
    --match-path "$match_path" --match-test "$match_test")"; then
    printf '%s\n' "$json" | jq -r '.[].test_results | to_entries[]
      | select(.value.status != "Success") | "\(.key): \(.value.status) \(.value.reason // "")"' >&2 || true
    printf 'script-broadcast: %s failed; rerun it with -vvvv for traces\n' "$match_path" >&2
    return 1
  fi
  printf '%s\n' "$json" | jq -e '[.[].test_results[]] | length > 0 and all(.status == "Success")' >/dev/null 2>&1 \
    || { printf 'script-broadcast: %s skipped or selected no wallet-mode test\n' "$match_path" >&2; return 1; }
  printf '%s\n' "$json" | jq -r '.[].test_results | keys[] | "[PASS] " + .'
}

run_wallet_mode_tests test/unit/ScriptBroadcast.t.sol '.*'
run_wallet_mode_tests test/integration/DeploymentScripts.t.sol 'test_external'

echo "script-broadcast: PASS"
