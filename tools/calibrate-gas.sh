#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"
# Even an environment or input validation failure must invalidate a previous successful run.
mkdir -p deployments
rm -f deployments/gas-calibration.json
# shellcheck source=tools/deploy/config.sh
source "$REPO_ROOT/tools/deploy/config.sh"
_clear_tool_control_environment
_clear_profile_script_environment
_reject_dotenv_overrides "$REPO_ROOT"
unset RPC_URL DEPLOY_RPC_URL
for tool in forge cast jq python3; do
  command -v "$tool" >/dev/null || { printf 'Missing required tool: %s\n' "$tool" >&2; exit 1; }
done
export MANTLE_RPC_URL="${MANTLE_RPC_URL:-https://rpc.mantle.xyz}"
export ADAPTER_FORK=0 SWAP_FORK=0 GAS_FORK=1 RUN_EXTERNAL_WALLET_TEST=0
export FOUNDRY_PROFILE=production
blocks=(101698859 101873868)
if [[ -n "${GAS_FORK_BLOCK:-}" ]]; then
  [[ "$GAS_FORK_BLOCK" =~ ^[1-9][0-9]{0,11}$ ]] || { printf 'Invalid GAS_FORK_BLOCK\n' >&2; exit 1; }
  blocks=("$GAS_FORK_BLOCK")
fi
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
python3 tools/gas-report.py harness
bash tools/check-dependency-locks.sh
python3 tools/gas-report.py sources >"$scratch/sources.json"
version="$(forge --version | head -n 1)"
[[ "$version" == "forge Version: 1.8.5"* ]] || { printf 'Gas calibration requires Foundry 1.8.5\n' >&2; exit 1; }
chain="$(cast chain-id --rpc-url "$MANTLE_RPC_URL" --rpc-timeout 30 2>/dev/null)" || exit 1
[[ "$chain" == 5000 ]] || { printf 'Gas calibration requires Mantle mainnet chain 5000\n' >&2; exit 1; }
forge test --offline --threads 1 --match-path test/engine/ResourceGas.t.sol -vv --json >"$scratch/resources.json"
for block in "${blocks[@]}"; do
  export GAS_FORK_BLOCK="$block"
  hex_block="$(printf '0x%x' "$block")"
  cast rpc --rpc-url "$MANTLE_RPC_URL" --rpc-timeout 30 eth_getBlockByNumber "$hex_block" false \
    >"$scratch/block.json" 2>/dev/null || { printf 'Cannot read calibration block %s\n' "$block" >&2; exit 1; }
  jq -e --arg number "$hex_block" 'type == "object" and .number == $number
    and (.hash | test("^0x[0-9a-fA-F]{64}$")) and (.gasLimit | test("^0x[0-9a-fA-F]+$"))' \
    "$scratch/block.json" >/dev/null
  expected_hash=''
  case "$block" in
    101698859) expected_hash=0x2035f8847d6ee5979f8bd9b282137a07ba4e4b2bda85bdbc97609188d0465d7f ;;
    101873868) expected_hash=0x1264c4d57a57775265ead99dfc3f3f416b4a545f09b5d9122c7ea7ee2cc2a6f4 ;;
  esac
  if [[ -n "$expected_hash" ]]; then
    jq -e --arg hash "$expected_hash" '.hash == $hash' "$scratch/block.json" >/dev/null
  fi
  export GAS_FORK_BLOCK_HASH
  GAS_FORK_BLOCK_HASH="$(jq -r .hash "$scratch/block.json")"
  for venue in MOE_CLASSIC MOE_LB AGNI FLUXION OKU FUSIONX; do
    rm -f "deployments/quote-gas-$block-$venue.json"
  done
  printf 'Measuring quotes at block %s (%s)\n' "$block" "$GAS_FORK_BLOCK_HASH"
  # Run each venue in its own process so a long archive traversal cannot hide which sample set
  # failed and one venue's fork/backend state cannot contaminate another's measurements.
  for name in MoeClassic MoeLB Agni Fluxion Oku FusionX; do
    printf '  Quote venue: %s\n' "$name"
    # Retry only transient read-only RPC failures, preserving the pinned snapshot and all budgets.
    passed=false
    for attempt in 1 2 3; do
      # This is the cumulative test-matrix budget, not a single swap or Quoter cap.
      if forge test --offline --threads 1 --gas-limit 10000000000 --match-path test/adapter/MantleQuoteGasFork.t.sol \
        --match-test "^testGas$name\\(" -vv --json >"$scratch/quotes.json" 2>"$scratch/forge.stderr"; then
        passed=true
        break
      fi
      if ((attempt == 3)) || ! python3 - "$scratch/quotes.json" "$scratch/forge.stderr" <<'PYRPC'
import re
import sys
from pathlib import Path
messages = "\n".join(Path(p).read_text(errors="replace") for p in sys.argv[1:])
sys.exit(0 if re.search(r"failed to get storage|failed to get account|failed to get block|unexpected EOF|TLS handshake|peer closed connection|error sending request", messages, re.I) else 1)
PYRPC
      then
        break
      fi
      printf '  RPC read interrupted; retrying %s at the same block (attempt %s/3).\n' "$name" "$((attempt + 1))"
    done
    if [[ "$passed" != true ]]; then
      printf 'Quote calibration failed for %s; no successful aggregate report was produced.\n' "$name" >&2
      # Test status is safe to print; raw RPC diagnostics can contain endpoint credentials.
      jq -r 'to_entries[] | .value.test_results | to_entries[] | "  " + .key + ": " + .value.status' \
        "$scratch/quotes.json" 2>/dev/null || true
      exit 1
    fi
    jq -e '[.[].test_results[]] | length == 1 and all(.[]; .status == "Success")' "$scratch/quotes.json" >/dev/null
  done
  cast rpc --rpc-url "$MANTLE_RPC_URL" --rpc-timeout 30 eth_getBlockByNumber "$hex_block" false \
    >"$scratch/after.json" 2>/dev/null || { printf 'Cannot recheck calibration block\n' >&2; exit 1; }
  jq -e --arg hash "$GAS_FORK_BLOCK_HASH" '.hash == $hash' "$scratch/after.json" >/dev/null
  # Retain only public snapshot identity; never persist the RPC endpoint.
  jq '{number,hash,gasLimit,timestamp}' "$scratch/block.json" >"deployments/gas-block-$block.json"
done
bash tools/check-dependency-locks.sh
python3 tools/gas-report.py build --sources "$scratch/sources.json" --resources "$scratch/resources.json" --blocks "${blocks[@]}" \
  --foundry "$version" --output deployments/gas-calibration.json
printf 'Measured report: deployments/gas-calibration.json. Profiles were not overwritten. No transaction was broadcast.\n'
