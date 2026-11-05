#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TEMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEMP_ROOT"' EXIT
mkdir -p "$TEMP_ROOT/tools/deploy" "$TEMP_ROOT/test/tools" "$TEMP_ROOT/bin"
cp "$REPO_ROOT/tools/verify-local.sh" "$TEMP_ROOT/tools/verify-local.sh"
cp "$REPO_ROOT/tools/calibrate-gas.sh" "$TEMP_ROOT/tools/calibrate-gas.sh"
cp "$REPO_ROOT/tools/deploy/config.sh" "$TEMP_ROOT/tools/deploy/config.sh"
for file in build-release-artifacts check-contract-sizes check-dependency-locks check-storage-layout check-interface-abi; do
  cat >"$TEMP_ROOT/tools/$file.sh" <<'GATE'
#!/usr/bin/env bash
printf 'gate\n' >>"${ACCEPTANCE_GATE_LOG:?}"
GATE
done
for file in script-broadcast release-artifacts contract-sizes dependency-locks storage-layout interface-abi deployment-config local-acceptance mantle-fork; do
  cat >"$TEMP_ROOT/test/tools/$file.sh" <<'SUITE'
#!/usr/bin/env bash
printf 'suite %s\n' "${0##*/}" >>"${ACCEPTANCE_GATE_LOG:?}"
SUITE
done
for file in tools/gas-report.py test/tools/gas-report.py test/tools/e2e.py test/tools/live-e2e.py test/tools/adapter-revision.py test/tools/coverage.py; do
  cat >"$TEMP_ROOT/$file" <<'PYGATE'
import os
with open(os.environ["ACCEPTANCE_GATE_LOG"], "a") as out:
    out.write("gas gate " + __file__.split("/")[-1] + "\n")
PYGATE
done
cat >"$TEMP_ROOT/inventory.json" <<'JSON'
{
  "test/router/Zulu.t.sol": {"ZuluTest": ["testLast"]},
  "test/adapter/MantleQuoteGasFork.t.sol": {"QuoteGasTest": ["testGas"]},
  "test/adapter/MantleFork.t.sol": {"NetworkTest": ["testFork"]},
  "test/adapter/MantleForkMoeOracle.t.sol": {"MoeOracleTest": ["testForkMoeOracle"]},
  "test/adapter/MantleForkV3Oracle.t.sol": {"V3OracleTest": ["testForkV3Oracle"]},
  "test/integration/MantleSwapFork.t.sol": {"SwapNetworkTest": ["testForkSwap"]},
  "test/adapter/Alpha.t.sol": {"AlphaTest": ["testSecond", "testFirst"]}
}
JSON
cat >"$TEMP_ROOT/bin/forge" <<'FORGE'
#!/usr/bin/env bash
set -euo pipefail
for name in FOUNDRY_ETH_RPC_URL FOUNDRY_PROFILE FOUNDRY_MATCH_TEST FOUNDRY_FFI ETH_RPC_URL foundry_optimizer_runs DEPLOYER_PRIVATE_KEY BROADCAST_SENDER CONTRACT_SIZE_ARTIFACT_ROOT CONTRACT_SIZE_SKIP_BUILD INTERFACE_ABI_SKIP_BUILD; do
  [[ -z "${!name+x}" ]] || { printf 'inherited override: %s\n' "$name" >&2; exit 1; }
done
[[ "${ADAPTER_FORK:-}" == 0 && "${SWAP_FORK:-}" == 0 && "${RUN_EXTERNAL_WALLET_TEST:-}" == 0 ]]
printf '%s\n' "$*" >>"${ACCEPTANCE_TEST_LOG:?}"
[[ "${1:-}" == test ]] || exit 0
if [[ " $* " == *' --list '* ]]; then
  [[ " $* " == *' --no-match-path test/**/Mantle*Fork*.t.sol '* ]]
  case "${ACCEPTANCE_DISCOVERY:-valid}" in
    empty) printf '{}\n' ;;
    malformed) printf 'not JSON\n' ;;
    invalid) printf '{"test/Bad.t.sol":{"BadTest":"not an array"}}\n' ;;
    unfiltered) cat "${ACCEPTANCE_INVENTORY:?}" ;;
    fork-only) jq --arg path "${ACCEPTANCE_FORK_PATH:?}" 'with_entries(select(.key == $path))' "${ACCEPTANCE_INVENTORY:?}" ;;
    *) jq 'del(."test/adapter/MantleQuoteGasFork.t.sol", ."test/adapter/MantleFork.t.sol", ."test/adapter/MantleForkMoeOracle.t.sol",
      ."test/adapter/MantleForkV3Oracle.t.sol", ."test/integration/MantleSwapFork.t.sol")' "${ACCEPTANCE_INVENTORY:?}" ;;
  esac
  exit 0
fi
[[ "${!#}" != "${ACCEPTANCE_FAIL_TEST:-}" ]] || exit 42
case "${ACCEPTANCE_RESULT:-success}" in
  empty) printf '{}\n' ;;
  skipped) printf '{"fixture:Test":{"test_results":{"testSelected()":{"status":"Skipped"}}}}\n' ;;
  *) printf '{"fixture:Test":{"test_results":{"testSelected()":{"status":"Success"}}}}\n' ;;
esac
FORGE
chmod +x "$TEMP_ROOT/bin/forge"
# jq is real: the test exercises the inventory and result parsers rather than mocking them.
for tool in cast task yq git shellcheck; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TEMP_ROOT/bin/$tool"
  chmod +x "$TEMP_ROOT/bin/$tool"
done
export ACCEPTANCE_TEST_LOG="$TEMP_ROOT/calls.log" ACCEPTANCE_GATE_LOG="$TEMP_ROOT/gates.log"
export ACCEPTANCE_INVENTORY="$TEMP_ROOT/inventory.json"
discovery='test --offline --no-dynamic-test-linking --threads 1 --no-match-path test/**/Mantle*Fork*.t.sol --list --json'
first_test='test --offline --no-dynamic-test-linking --threads 1 --json --match-path test/adapter/Alpha.t.sol --match-contract ^AlphaTest$ --match-test ^testFirst\('
expected_calls="$(printf '%s\n' 'fmt --check' "$discovery" "$first_test" \
  'test --offline --no-dynamic-test-linking --threads 1 --json --match-path test/adapter/Alpha.t.sol --match-contract ^AlphaTest$ --match-test ^testSecond\(' \
  'test --offline --no-dynamic-test-linking --threads 1 --json --match-path test/router/Zulu.t.sol --match-contract ^ZuluTest$ --match-test ^testLast\(')"
env PATH="$TEMP_ROOT/bin:$PATH" FOUNDRY_ETH_RPC_URL=https://rpc.invalid FOUNDRY_PROFILE=wrong \
  FOUNDRY_MATCH_TEST=NoTests FOUNDRY_FFI=true ETH_RPC_URL=https://rpc.invalid foundry_optimizer_runs=1 \
  CONTRACT_SIZE_ARTIFACT_ROOT=/wrong CONTRACT_SIZE_SKIP_BUILD=1 INTERFACE_ABI_SKIP_BUILD=1 \
  DEPLOYER_PRIVATE_KEY=invalid BROADCAST_SENDER=stale ADAPTER_FORK=1 SWAP_FORK=1 RUN_EXTERNAL_WALLET_TEST=1 \
  bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null
[[ "$(cat "$ACCEPTANCE_TEST_LOG")" == "$expected_calls" ]]
[[ "$(cat "$ACCEPTANCE_GATE_LOG")" == *'suite mantle-fork.sh'* ]]
[[ "$(cat "$ACCEPTANCE_GATE_LOG")" == *'gas gate'* ]]
if ! grep -q '^gas gate e2e.py$' "$ACCEPTANCE_GATE_LOG"; then
  printf 'local-acceptance: E2E runner unit tests were not executed\n' >&2; exit 1
fi
if ! grep -q '^gas gate live-e2e.py$' "$ACCEPTANCE_GATE_LOG"; then
  printf 'local-acceptance: live E2E runner unit tests were not executed\n' >&2; exit 1
fi
if ! grep -q '^gas gate coverage.py$' "$ACCEPTANCE_GATE_LOG"; then
  printf 'local-acceptance: coverage reporter unit tests were not executed\n' >&2; exit 1
fi
if ! grep -q '^gas gate adapter-revision.py$' "$ACCEPTANCE_GATE_LOG"; then
  printf 'local-acceptance: adapter revision tests were not executed\n' >&2; exit 1
fi
# A failed test stops before later tests, wallet scripts, or release gates.
: >"$ACCEPTANCE_TEST_LOG"
: >"$ACCEPTANCE_GATE_LOG"
if env PATH="$TEMP_ROOT/bin:$PATH" ACCEPTANCE_FAIL_TEST='^testFirst\(' \
  bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null 2>&1; then
  printf 'local-acceptance: a failed test was ignored\n' >&2; exit 1
fi
[[ "$(cat "$ACCEPTANCE_TEST_LOG")" == "$(printf '%s\n' 'fmt --check' "$discovery" "$first_test")" ]]
[[ ! -s "$ACCEPTANCE_GATE_LOG" ]]
# "unfiltered" returns the fork suites despite the exclusion; the inventory guard must reject them.
for discovery_case in empty malformed invalid unfiltered; do
  : >"$ACCEPTANCE_TEST_LOG"
  if env PATH="$TEMP_ROOT/bin:$PATH" ACCEPTANCE_DISCOVERY="$discovery_case" \
    bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null 2>&1; then
    printf 'local-acceptance: %s discovery was accepted\n' "$discovery_case" >&2; exit 1
  fi
  [[ "$(cat "$ACCEPTANCE_TEST_LOG")" == "$(printf '%s\n' 'fmt --check' "$discovery")" ]]
  [[ ! -s "$ACCEPTANCE_GATE_LOG" ]]
done
# Reject each network-backed suite independently so one guard cannot mask another missing guard.
for fork_path in test/adapter/MantleQuoteGasFork.t.sol test/adapter/MantleFork.t.sol test/adapter/MantleForkMoeOracle.t.sol \
  test/adapter/MantleForkV3Oracle.t.sol test/integration/MantleSwapFork.t.sol; do
  : >"$ACCEPTANCE_TEST_LOG"
  if env PATH="$TEMP_ROOT/bin:$PATH" ACCEPTANCE_DISCOVERY=fork-only ACCEPTANCE_FORK_PATH="$fork_path" \
    bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null 2>&1; then
    printf 'local-acceptance: fork suite %s was accepted\n' "$fork_path" >&2; exit 1
  fi
  [[ "$(cat "$ACCEPTANCE_TEST_LOG")" == "$(printf '%s\n' 'fmt --check' "$discovery")" ]]
  [[ ! -s "$ACCEPTANCE_GATE_LOG" ]]
done
for result_case in empty skipped; do
  : >"$ACCEPTANCE_TEST_LOG"
  if env PATH="$TEMP_ROOT/bin:$PATH" ACCEPTANCE_RESULT="$result_case" \
    bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null 2>&1; then
    printf 'local-acceptance: %s test result was accepted\n' "$result_case" >&2; exit 1
  fi
  [[ "$(cat "$ACCEPTANCE_TEST_LOG")" == "$(printf '%s\n' 'fmt --check' "$discovery" "$first_test")" ]]
  [[ ! -s "$ACCEPTANCE_GATE_LOG" ]]
done
# Forge would load a project .env automatically, and the project keeps no settings there, so any
# .env stops acceptance before the first Forge call or gate: one that only sets the fork opt-ins
# this script overrides anyway, and one that sets a Foundry override.
dotenv_path="$(cd "$TEMP_ROOT" && pwd -P)/.env"
for dotenv_case in harmless unsafe; do
  : >"$ACCEPTANCE_TEST_LOG"
  : >"$ACCEPTANCE_GATE_LOG"
  case "$dotenv_case" in
    harmless) printf 'ADAPTER_FORK=1\nSWAP_FORK=1\nRUN_EXTERNAL_WALLET_TEST=1\n' >"$TEMP_ROOT/.env" ;;
    unsafe) printf 'FOUNDRY_ETH_RPC_URL=https://rpc.invalid\n' >"$TEMP_ROOT/.env" ;;
  esac
  if env PATH="$TEMP_ROOT/bin:$PATH" bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null 2>"$TEMP_ROOT/refusal.log"; then
    printf 'local-acceptance: %s .env was accepted\n' "$dotenv_case" >&2; exit 1
  fi
  # Explicit checks: the macOS system bash 3.2 does not apply set -e to a failing [[ ]].
  if [[ -s "$ACCEPTANCE_TEST_LOG" || -s "$ACCEPTANCE_GATE_LOG" ]]; then
    printf 'local-acceptance: Forge or a gate ran despite the %s .env\n' "$dotenv_case" >&2; exit 1
  fi
  if ! grep -Fq "found $dotenv_path; this project does not use a .env" "$TEMP_ROOT/refusal.log"; then
    printf 'local-acceptance: the %s .env refusal was not reported\n' "$dotenv_case" >&2; exit 1
  fi
done
# The calibration runner shares the same refusal policy and must also invalidate stale reports.
mkdir -p "$TEMP_ROOT/deployments"
printf '{"stale":true}\n' >"$TEMP_ROOT/deployments/gas-calibration.json"
: >"$ACCEPTANCE_TEST_LOG"
: >"$ACCEPTANCE_GATE_LOG"
if env PATH="$TEMP_ROOT/bin:$PATH" bash "$TEMP_ROOT/tools/calibrate-gas.sh" >/dev/null 2>"$TEMP_ROOT/refusal.log"; then
  printf 'local-acceptance: gas calibration accepted a project .env\n' >&2; exit 1
fi
if [[ -s "$ACCEPTANCE_TEST_LOG" || -s "$ACCEPTANCE_GATE_LOG" || -e "$TEMP_ROOT/deployments/gas-calibration.json" ]]; then
  printf 'local-acceptance: gas calibration ran a tool or retained a stale report despite .env\n' >&2; exit 1
fi
if ! grep -Fq "found $dotenv_path; this project does not use a .env" "$TEMP_ROOT/refusal.log"; then
  printf 'local-acceptance: gas calibration did not report the .env refusal\n' >&2; exit 1
fi
printf 'local-acceptance: PASS\n'
