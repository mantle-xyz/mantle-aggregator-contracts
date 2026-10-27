#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly ROOT_DIR
readonly ARTIFACT_ROOT="${CONTRACT_SIZE_ARTIFACT_ROOT:-$ROOT_DIR/out-production}"
readonly SKIP_BUILD="${CONTRACT_SIZE_SKIP_BUILD:-0}"
# The gate fails at the limit itself, one byte before EIP-170/EIP-3860 would reject the code, so a
# release never ships with zero margin.
readonly EIP170_LIMIT=24576
readonly EIP3860_LIMIT=49152

command -v jq >/dev/null || { echo "contract-size gate: jq is required" >&2; exit 1; }

if [[ "$SKIP_BUILD" != 0 && "$SKIP_BUILD" != 1 ]]; then
  echo "contract-size gate: CONTRACT_SIZE_SKIP_BUILD must be 0 or 1" >&2
  exit 1
fi
if [[ "$SKIP_BUILD" == 0 ]]; then
  command -v forge >/dev/null || { echo "contract-size gate: forge is required" >&2; exit 1; }
  # --force is required: a warm cache with an empty output directory otherwise reports success
  # without recreating the artifacts this gate reads.
  (cd "$ROOT_DIR" && FOUNDRY_PROFILE=production forge build --offline --quiet --force)
fi

bytecode_size() {
  local artifact="$1"
  local field="$2"
  local label="$3"
  local object
  object="$(jq -er --arg field "$field" '
    .[$field] as $value
    | if ($value | type) == "object" then $value.object else $value end
    | select(type == "string" and startswith("0x") and length > 2 and ((length - 2) % 2 == 0))
  ' "$artifact")" || {
    echo "contract-size gate: $label has no valid $field object in $artifact" >&2
    exit 1
  }
  echo "$(( (${#object} - 2) / 2 ))"
}

check_contract() {
  local source="$1"
  local contract="$2"
  local artifact="$ARTIFACT_ROOT/$source/$contract.json"
  [[ -f "$artifact" ]] || {
    echo "contract-size gate: missing production artifact $artifact" >&2
    exit 1
  }

  local runtime_size initcode_size
  runtime_size="$(bytecode_size "$artifact" deployedBytecode "$contract runtime")"
  initcode_size="$(bytecode_size "$artifact" bytecode "$contract initcode")"

  if (( runtime_size >= EIP170_LIMIT )); then
    echo "contract-size gate: $contract runtime $runtime_size is at or above EIP-170 limit $EIP170_LIMIT" >&2
    exit 1
  fi
  if (( initcode_size >= EIP3860_LIMIT )); then
    echo "contract-size gate: $contract initcode $initcode_size is at or above EIP-3860 limit $EIP3860_LIMIT" >&2
    exit 1
  fi

  echo "contract-size gate: $contract runtime=$runtime_size eip170Margin=$((EIP170_LIMIT - runtime_size)) initcode=$initcode_size eip3860Margin=$((EIP3860_LIMIT - initcode_size))"
}

# Exact source/contract pairs are intentional. Test and script artifacts, including oversized
# mocks and harnesses, must not enter this production deployment gate. Add every new production
# contract here explicitly.
check_contract MantleAggregator.sol MantleAggregator

check_contract AggregatorRouter.sol AggregatorRouter
check_contract RouterEngine.sol RouterEngine

check_contract AdapterRegistry.sol AdapterRegistry
check_contract MoeClassicAdapter.sol MoeClassicExecutor
check_contract MoeClassicAdapter.sol MoeClassicQuoter
check_contract MoeLBAdapter.sol MoeLBExecutor
check_contract MoeLBAdapter.sol MoeLBQuoter
check_contract V3Adapter.sol V3Executor
check_contract V3Adapter.sol V3Quoter
check_contract MantlePropAmmAdapter.sol MantlePropAmmExecutor
check_contract MantlePropAmmAdapter.sol MantlePropAmmQuoter
