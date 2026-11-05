#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"
readonly FORK_CHAIN_ID=5000 FORK_BLOCK=101698859 FORK_BLOCK_HEX=0x60fcd2b
readonly FORK_BLOCK_HASH=0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f
readonly REPORT=deployments/mantle-fork-report.json
scratch="$(mktemp -d)"
mkdir -p deployments
# An early configuration failure must never leave a previous successful report behind.
rm -f "$REPORT"
printf '[]\n' >"$scratch/results.json"
status=failed
stage=environment
rpc_verified=false
forge_version=unknown

write_report() {
  local code=$?
  trap - EXIT
  # Do not retain raw Forge diagnostics: an archive RPC error can include a private URL.
  if ! jq -n --arg status "$status" --arg stage "$stage" --arg version "$forge_version" \
    --arg generatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson chainId "$FORK_CHAIN_ID" --argjson blockNumber "$FORK_BLOCK" \
    --arg blockHash "$FORK_BLOCK_HASH" --argjson rpcVerified "$rpc_verified" \
    --slurpfile tests "$scratch/results.json" \
    '{status: $status, stage: $stage, generatedAt: $generatedAt, foundryVersion: $version, chainId: $chainId,
      blockNumber: $blockNumber, blockHash: $blockHash, rpcVerified: $rpcVerified,
      tests: $tests[0], testCount: ($tests[0] | length),
      successful: ([$tests[0][] | select(.status == "Success")] | length)}' >"$scratch/report.json" \
    || ! mv "$scratch/report.json" "$REPORT"; then
    printf 'mantle-fork: cannot write the local verification report\n' >&2
    code=1
  fi
  rm -rf "$scratch"
  exit "$code"
}
trap write_report EXIT
fail() { printf 'mantle-fork: %s\n' "$1" >&2; exit 1; }
# shellcheck source=tools/deploy/config.sh
source "$REPO_ROOT/tools/deploy/config.sh"
_clear_tool_control_environment
_clear_profile_script_environment
unset RPC_URL DEPLOY_RPC_URL
# Forge would load a project .env automatically; refuse one before the first Forge or RPC call.
_reject_project_dotenv "$REPO_ROOT"
for tool in forge cast jq; do
  command -v "$tool" >/dev/null || { printf 'Missing required tool: %s\n' "$tool" >&2; exit 1; }
done

# This is an RPC-backed local EVM test, never a broadcasting or signing entry point.
export MANTLE_RPC_URL="${MANTLE_RPC_URL:-https://rpc.mantle.xyz}"
export ADAPTER_FORK=1 SWAP_FORK=1 RUN_EXTERNAL_WALLET_TEST=0
stage=toolchain
forge_version="$(forge --version 2>/dev/null | head -n 1)" || fail 'cannot read Foundry version'

stage=rpc_chain
chain_id="$(cast chain-id --rpc-url "$MANTLE_RPC_URL" --rpc-timeout 30 2>/dev/null)" \
  || fail 'cannot read RPC chain ID; check archive RPC connectivity'
[[ "$chain_id" == "$FORK_CHAIN_ID" ]] || fail 'RPC is not Mantle mainnet (chain ID 5000)'
stage=rpc_block
cast rpc --rpc-url "$MANTLE_RPC_URL" --rpc-timeout 30 eth_getBlockByNumber "$FORK_BLOCK_HEX" false \
  >"$scratch/block.json" 2>/dev/null || fail 'cannot read the pinned block; use an archive RPC'
jq -e --arg number "$FORK_BLOCK_HEX" --arg hash "$FORK_BLOCK_HASH" \
  'type == "object" and .number == $number and .hash == $hash' "$scratch/block.json" >/dev/null 2>&1 \
  || fail 'RPC returned a missing or mismatched pinned block'
rpc_verified=true

stage=tests
forge_code=0
forge test --offline --threads 1 --json --match-path 'test/**/Mantle*Fork*.t.sol' --no-match-path 'test/adapter/{MantleQuoteGasFork,MantleSepoliaPropAmmFork}.t.sol' \
  >"$scratch/forge.json" 2>"$scratch/forge.stderr" || forge_code=$?
# Reject malformed/empty results, missing suites and skipped tests even when Forge exits zero.
if ! jq -e '
  type == "object" and length > 0 and all(.[];
    type == "object" and (.test_results | type == "object") and
    all(.test_results[]; type == "object" and (.status | type == "string")))
' "$scratch/forge.json" >/dev/null 2>&1; then
  fail 'Forge did not return valid test results; check compilation and archive RPC availability'
fi
jq '[to_entries[] | .key as $suite | .value.test_results | to_entries[] |
  {suite: $suite, test: .key, status: .value.status}]' "$scratch/forge.json" >"$scratch/results.json"
for suite in \
  test/adapter/MantleFork.t.sol:AdapterMantleForkTest \
  test/adapter/MantleForkMoeOracle.t.sol:AdapterMantleForkMoeOracleTest \
  test/adapter/MantleForkV3Oracle.t.sol:AdapterMantleForkV3OracleTest \
  test/integration/MantleSwapFork.t.sol:MantleSwapForkTest; do
  jq -e --arg suite "$suite" '[.[] | select(.suite == $suite)] | length > 0' \
    "$scratch/results.json" >/dev/null || fail 'an expected fork suite selected no tests'
done
jq -r '.[] | "[\(.status)] \(.suite):\(.test)"' "$scratch/results.json"
[[ "$forge_code" == 0 ]] || fail "Forge failed; test statuses are recorded in $REPORT"
jq -e 'length > 0 and all(.[]; .status == "Success")' "$scratch/results.json" >/dev/null \
  || fail "a fork test failed or was skipped; inspect $REPORT"
status=success
stage=complete
printf 'Mantle fork checks passed at block %s. Report: %s. No transaction was broadcast.\n' "$FORK_BLOCK" "$REPORT"
