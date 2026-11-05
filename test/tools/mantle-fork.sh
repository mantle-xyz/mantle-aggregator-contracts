#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TEMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEMP_ROOT"' EXIT
mkdir -p "$TEMP_ROOT/tools/deploy" "$TEMP_ROOT/bin"
cp "$REPO_ROOT/tools/verify-mantle-fork.sh" "$TEMP_ROOT/tools/verify-mantle-fork.sh"
cp "$REPO_ROOT/tools/deploy/config.sh" "$TEMP_ROOT/tools/deploy/config.sh"
cat >"$TEMP_ROOT/bin/cast" <<'CAST'
#!/usr/bin/env bash
set -euo pipefail
for name in FOUNDRY_ETH_RPC_URL ETH_RPC_URL RPC_URL DEPLOY_RPC_URL DEPLOYER_PRIVATE_KEY BROADCAST_SENDER; do
  [[ -z "${!name+x}" ]] || exit 31
done
printf '%s\n' "$1" >>"${FORK_CALL_LOG:?}"
case "$1" in
  chain-id)
    [[ "$#" == 5 && "$2" == --rpc-url && "$3" == "$FORK_EXPECT_RPC" ]]
    [[ "$4" == --rpc-timeout && "$5" == 30 ]]
    case "${FORK_TEST_CASE:-}" in
      chain-error) printf 'private endpoint %s\n' "$3" >&2; exit 32 ;;
      wrong-chain) printf '1\n' ;;
      *) printf '5000\n' ;;
    esac
    ;;
  rpc)
    [[ "$#" == 8 && "$2" == --rpc-url && "$3" == "$FORK_EXPECT_RPC" ]]
    [[ "$4" == --rpc-timeout && "$5" == 30 ]]
    [[ "$6" == eth_getBlockByNumber && "$7" == 0x60fcd2b && "$8" == false ]]
    number=0x60fcd2b
    hash=0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f
    case "${FORK_TEST_CASE:-}" in
      block-error) printf 'private endpoint %s\n' "$3" >&2; exit 33 ;;
      missing-block) printf 'null\n'; exit 0 ;;
      wrong-hash) hash=0xdeadbeef ;;
      wrong-block) number=0x1 ;;
    esac
    jq -n --arg number "$number" --arg hash "$hash" '{number: $number, hash: $hash}'
    ;;
  *) exit 34 ;;
esac
CAST
cat >"$TEMP_ROOT/bin/forge" <<'FORGE'
#!/usr/bin/env bash
set -euo pipefail
for name in FOUNDRY_ETH_RPC_URL FOUNDRY_PROFILE FOUNDRY_MATCH_TEST FOUNDRY_FFI ETH_RPC_URL foundry_optimizer_runs DEPLOYER_PRIVATE_KEY BROADCAST_MODE BROADCAST_SENDER RPC_URL DEPLOY_RPC_URL; do
  [[ -z "${!name+x}" ]] || exit 41
done
[[ "$MANTLE_RPC_URL" == "$FORK_EXPECT_RPC" ]]
[[ "$ADAPTER_FORK" == 1 && "$SWAP_FORK" == 1 && "$RUN_EXTERNAL_WALLET_TEST" == 0 ]]
printf '%s\n' "$*" >>"${FORK_CALL_LOG:?}"
if [[ "$*" == --version ]]; then
  printf 'forge Version: 1.8.5\nCommit SHA: fixture\n'
  exit 0
fi
[[ "$*" == 'test --offline --threads 1 --json --match-path test/**/Mantle*Fork*.t.sol --no-match-path test/adapter/{MantleQuoteGasFork,MantleSepoliaPropAmmFork}.t.sol' ]]
# The parent must not disclose raw RPC diagnostics even when a provider echoes credentials.
printf 'archive endpoint %s\n' "$MANTLE_RPC_URL" >&2
case "${FORK_TEST_CASE:-}" in
  empty) printf '{}\n'; exit 0 ;;
  malformed) printf 'not JSON\n'; exit 0 ;;
  invalid-results) printf '{"suite":{"test_results":[]}}\n'; exit 0 ;;
esac
filter='.'
case "${FORK_TEST_CASE:-}" in
  failed) filter='.["test/integration/MantleSwapFork.t.sol:MantleSwapForkTest"].test_results["testSwap()"].status = "Failure"' ;;
  skipped) filter='.["test/integration/MantleSwapFork.t.sol:MantleSwapForkTest"].test_results["testSwap()"].status = "Skipped"' ;;
  missing-adapter) filter='del(.["test/adapter/MantleFork.t.sol:AdapterMantleForkTest"])' ;;
  missing-swap) filter='del(.["test/integration/MantleSwapFork.t.sol:MantleSwapForkTest"])' ;;
  zero-adapter) filter='.["test/adapter/MantleFork.t.sol:AdapterMantleForkTest"].test_results = {}' ;;
  zero-swap) filter='.["test/integration/MantleSwapFork.t.sol:MantleSwapForkTest"].test_results = {}' ;;
  missing-moe-oracle) filter='del(.["test/adapter/MantleForkMoeOracle.t.sol:AdapterMantleForkMoeOracleTest"])' ;;
  zero-moe-oracle) filter='.["test/adapter/MantleForkMoeOracle.t.sol:AdapterMantleForkMoeOracleTest"].test_results = {}' ;;
  failed-moe-oracle) filter='.["test/adapter/MantleForkMoeOracle.t.sol:AdapterMantleForkMoeOracleTest"].test_results["testMoeOracle()"].status = "Failure"' ;;
  skipped-moe-oracle) filter='.["test/adapter/MantleForkMoeOracle.t.sol:AdapterMantleForkMoeOracleTest"].test_results["testMoeOracle()"].status = "Skipped"' ;;
  missing-v3-oracle) filter='del(.["test/adapter/MantleForkV3Oracle.t.sol:AdapterMantleForkV3OracleTest"])' ;;
  zero-v3-oracle) filter='.["test/adapter/MantleForkV3Oracle.t.sol:AdapterMantleForkV3OracleTest"].test_results = {}' ;;
  failed-v3-oracle) filter='.["test/adapter/MantleForkV3Oracle.t.sol:AdapterMantleForkV3OracleTest"].test_results["testV3Oracle()"].status = "Failure"' ;;
  skipped-v3-oracle) filter='.["test/adapter/MantleForkV3Oracle.t.sol:AdapterMantleForkV3OracleTest"].test_results["testV3Oracle()"].status = "Skipped"' ;;
esac
jq "$filter" <<'JSON'
{
  "test/adapter/MantleFork.t.sol:AdapterMantleForkTest": {
    "test_results": {"testAdapter()": {"status": "Success", "reason": "private diagnostic"}}
  },
  "test/adapter/MantleForkMoeOracle.t.sol:AdapterMantleForkMoeOracleTest": {
    "test_results": {"testMoeOracle()": {"status": "Success", "reason": "private diagnostic"}}
  },
  "test/adapter/MantleForkV3Oracle.t.sol:AdapterMantleForkV3OracleTest": {
    "test_results": {"testV3Oracle()": {"status": "Success", "reason": "private diagnostic"}}
  },
  "test/integration/MantleSwapFork.t.sol:MantleSwapForkTest": {
    "test_results": {"testSwap()": {"status": "Success", "reason": "private diagnostic"}}
  }
}
JSON
[[ "${FORK_TEST_CASE:-}" != nonzero ]] || exit 42
FORGE
chmod +x "$TEMP_ROOT/bin/cast" "$TEMP_ROOT/bin/forge"
export FORK_CALL_LOG="$TEMP_ROOT/calls.log"
export FORK_EXPECT_RPC=https://rpc.mantle.xyz
report="$TEMP_ROOT/deployments/mantle-fork-report.json"
output="$TEMP_ROOT/output.log"
expected_calls="$(printf '%s\n' --version chain-id rpc \
  'test --offline --threads 1 --json --match-path test/**/Mantle*Fork*.t.sol --no-match-path test/adapter/{MantleQuoteGasFork,MantleSepoliaPropAmmFork}.t.sol')"
run_fixture() {
  env PATH="$TEMP_ROOT/bin:$PATH" FOUNDRY_ETH_RPC_URL=https://wrong.invalid FOUNDRY_PROFILE=wrong \
    FOUNDRY_MATCH_TEST=NoTests FOUNDRY_FFI=true ETH_RPC_URL=https://wrong.invalid foundry_optimizer_runs=1 \
    DEPLOYER_PRIVATE_KEY=invalid BROADCAST_MODE=PRIVATE_KEY BROADCAST_SENDER=stale \
    RPC_URL=https://wrong.invalid DEPLOY_RPC_URL=https://wrong.invalid \
    ADAPTER_FORK=0 SWAP_FORK=0 RUN_EXTERNAL_WALLET_TEST=1 \
    bash "$TEMP_ROOT/tools/verify-mantle-fork.sh" >"$output" 2>&1
}
# Defaults and explicitly disabled inherited opt-ins cannot turn the test into a false pass.
unset MANTLE_RPC_URL
run_fixture
[[ "$(cat "$FORK_CALL_LOG")" == "$expected_calls" ]]
jq -e '.status == "success" and .stage == "complete" and .rpcVerified == true
  and .chainId == 5000 and .blockNumber == 101698859 and .testCount == 4 and .successful == 4
  and .foundryVersion == "forge Version: 1.8.5"
  and (.generatedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
  and all(.tests[]; .status == "Success" and (has("reason") | not))' "$report" >/dev/null

# A caller may select a private archive endpoint, but neither output nor report may disclose it.
export MANTLE_RPC_URL=https://archive.invalid/private-credential
export FORK_EXPECT_RPC="$MANTLE_RPC_URL"
: >"$FORK_CALL_LOG"
run_fixture
[[ "$(cat "$FORK_CALL_LOG")" == "$expected_calls" ]]
[[ "$(cat "$output" "$report")" != *private-credential* ]]

for failure in chain-error wrong-chain block-error missing-block wrong-hash wrong-block \
  empty malformed invalid-results failed skipped missing-adapter missing-swap zero-adapter zero-swap \
  missing-moe-oracle zero-moe-oracle failed-moe-oracle skipped-moe-oracle \
  missing-v3-oracle zero-v3-oracle failed-v3-oracle skipped-v3-oracle nonzero; do
  export FORK_TEST_CASE="$failure"
  : >"$FORK_CALL_LOG"
  if run_fixture; then
    printf 'mantle-fork regression: %s was accepted\n' "$failure" >&2
    exit 1
  fi
  jq -e '.status == "failed"' "$report" >/dev/null
  [[ "$(cat "$output" "$report")" != *private-credential* ]]
  case "$failure" in
    chain-error|wrong-chain)
      [[ "$(cat "$FORK_CALL_LOG")" == "$(printf '%s\n' --version chain-id)" ]]
      jq -e '.stage == "rpc_chain" and .rpcVerified == false and .testCount == 0' "$report" >/dev/null
      ;;
    block-error|missing-block|wrong-hash|wrong-block)
      [[ "$(cat "$FORK_CALL_LOG")" == "$(printf '%s\n' --version chain-id rpc)" ]]
      jq -e '.stage == "rpc_block" and .rpcVerified == false and .testCount == 0' "$report" >/dev/null
      ;;
    *)
      [[ "$(cat "$FORK_CALL_LOG")" == "$expected_calls" ]]
      jq -e '.stage == "tests" and .rpcVerified == true' "$report" >/dev/null
      ;;
  esac
done
unset FORK_TEST_CASE
# Forge would load a project .env automatically, and the project keeps no settings there, so any
# .env stops the run before the first Forge or RPC call: one that only sets the fork opt-ins this
# script overrides anyway, and one that sets a Foundry override. A refused early run replaces a
# prior successful report with a failed environment result.
dotenv_path="$(cd "$TEMP_ROOT" && pwd -P)/.env"
for dotenv_case in harmless unsafe; do
  rm -f "$TEMP_ROOT/.env"
  run_fixture
  jq -e '.status == "success"' "$report" >/dev/null
  : >"$FORK_CALL_LOG"
  case "$dotenv_case" in
    harmless) printf 'ADAPTER_FORK=0\nSWAP_FORK=0\nRUN_EXTERNAL_WALLET_TEST=1\n' >"$TEMP_ROOT/.env" ;;
    unsafe) printf 'FOUNDRY_ETH_RPC_URL=https://wrong.invalid\n' >"$TEMP_ROOT/.env" ;;
  esac
  if run_fixture; then
    printf 'mantle-fork regression: %s .env was accepted\n' "$dotenv_case" >&2
    exit 1
  fi
  # Explicit checks: the macOS system bash 3.2 does not apply set -e to a failing [[ ]].
  if [[ -s "$FORK_CALL_LOG" ]]; then
    printf 'mantle-fork regression: Forge or Cast ran despite the %s .env\n' "$dotenv_case" >&2
    exit 1
  fi
  jq -e '.status == "failed" and .stage == "environment" and .testCount == 0' "$report" >/dev/null
  if ! grep -Fq "found $dotenv_path; this project does not use a .env" "$output"; then
    printf 'mantle-fork regression: the %s .env refusal was not reported\n' "$dotenv_case" >&2
    exit 1
  fi
  if [[ "$(cat "$output" "$report")" == *private-credential* ]]; then
    printf 'mantle-fork regression: the %s .env refusal disclosed the RPC endpoint\n' "$dotenv_case" >&2
    exit 1
  fi
done
printf 'mantle-fork: PASS\n'
