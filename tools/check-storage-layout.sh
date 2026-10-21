#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT_DIR"

command -v forge >/dev/null || { echo "storage-layout gate: forge is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "storage-layout gate: jq is required" >&2; exit 1; }
command -v cast >/dev/null || { echo "storage-layout gate: cast is required" >&2; exit 1; }

# solc embeds AST ids in user-defined type ids (t_struct(Config)12_storage), and unrelated source
# edits move them, so they are stripped. Fixed-array lengths (t_array(t_uint256)3_storage) are not
# AST ids and are kept.
readonly STABLE_TYPE_ID='
  def stable_id:
    gsub("(?<id>t_(struct|enum|contract|userDefinedValueType)\\([^)]*\\))[0-9]+"; "\(.id)");
'

# Reduces a solc storage layout to what decides where state lives: each variable's label, slot,
# offset, and type, plus the type table (struct members, mapping keys/values, array bases). astId
# and contract change with unrelated source edits and are dropped at every level.
normalize_layout() {
  jq -S "$STABLE_TYPE_ID"'
    def stable_entry: {label, slot, offset, type: (.type | stable_id)};
    {
      storage: [.storage[] | stable_entry],
      types: ((.types // {}) | with_entries(
        .key |= stable_id
        | .value |= (
          (if has("members") then .members |= map(stable_entry) else . end)
          | (if has("key") then .key |= stable_id else . end)
          | (if has("value") then .value |= stable_id else . end)
          | (if has("base") then .base |= stable_id else . end)
        )
      ))
    }
  '
}

check_layout() {
  local contract="$1"
  local fixture="$2"
  local expected_fixture_hash="$3"
  local compiled_artifact="${4:-}"

  jq -e '
    (.contract | type == "string") and
    (.source | type == "string") and
    (.storage | type == "array") and
    (.types | type == "object")
  ' "$fixture" >/dev/null || { echo "storage-layout gate: malformed fixture $fixture" >&2; exit 1; }

  local fixture_hash
  fixture_hash="$(jq -cS . "$fixture" | cast keccak)"
  if [[ "$fixture_hash" != "$expected_fixture_hash" ]]; then
    echo "storage-layout gate: reviewed fixture changed for $contract" >&2
    echo "  expected: $expected_fixture_hash" >&2
    echo "  observed: $fixture_hash" >&2
    exit 1
  fi

  local fixture_contract source
  fixture_contract="$(jq -r '.contract' "$fixture")"
  source="$(jq -r '.source' "$fixture")"
  [[ "$fixture_contract" == "$contract" ]] || {
    echo "storage-layout gate: fixture contract mismatch for $contract" >&2
    exit 1
  }
  [[ -f "$source" ]] || { echo "storage-layout gate: missing source $source" >&2; exit 1; }

  local standard_layout
  # Inspect without cache so previously built artifacts without storageLayout output cannot
  # affect the result; retain the shared production cache/artifacts for other release gates.
  if [[ -n "$compiled_artifact" ]]; then
    standard_layout="$(jq '.storageLayout' "$compiled_artifact")"
  else
    standard_layout="$(FOUNDRY_PROFILE=production forge inspect "$source:$contract" storage-layout --json --offline --no-cache)"
  fi
  jq -e '(.storage | type == "array") and ((.types // {}) | type == "object")' \
    <<<"$standard_layout" >/dev/null 2>&1 || {
    echo "storage-layout gate: unreadable storage layout for $contract" >&2
    exit 1
  }
  # Two user-defined types that differ only by AST id would merge once normalized and hide a change.
  jq -e "$STABLE_TYPE_ID"'
    (.types // {}) | keys | (map(stable_id) | unique | length) == length
  ' <<<"$standard_layout" >/dev/null || {
    echo "storage-layout gate: $contract uses two user-defined types with the same name" >&2
    exit 1
  }

  local expected observed
  expected="$(normalize_layout <"$fixture")"
  observed="$(normalize_layout <<<"$standard_layout")"
  # RouterEngine configuration lives in immutable runtime code, never business storage.
  # Keep this architectural invariant even if someone edits the fixture and its pinned hash.
  if [[ "$contract" == RouterEngine ]]; then
    jq -e '.storage == [] and .types == {}' <<<"$observed" >/dev/null || {
      echo "storage-layout gate: RouterEngine must not use persistent storage" >&2
      exit 1
    }
  fi
  if [[ "$observed" != "$expected" ]]; then
    echo "storage-layout gate: $contract storage layout changed" >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$observed") >&2 || true
    exit 1
  fi

  echo "storage-layout gate: $contract OK ($fixture_hash, $(jq '.storage | length' <<<"$observed") storage variables)"
}

# Every production contract is pinned to a committed fixture of its full compiled storage layout,
# and the keccak256 of the fixture's `jq -cS .` line is pinned here, so accepting a layout change
# edits both the fixture and this gate under review. MantleAggregator has no state yet: the first
# state variable added to it fails here until the reviewed fixture and hash are updated together.
check_layout \
  "MantleAggregator" \
  "test/fixtures/storage-layout/MantleAggregator.json" \
  "0xfcaa42836f65e969aba35b36bf2a04d722933a6f06788bd7f694dc2cdf3175ac"

# Router production state and compiler-materialized ERC-7201 structs.
# Immutable Engine must continue to have an empty ordinary storage layout.
check_layout "AggregatorRouter" "test/fixtures/storage-layout/AggregatorRouter.json" "0x82cacf16d453ec166b29f142af5258518c8a6a6106770210c1c73893ff751830"
check_layout "RouterEngine" "test/fixtures/storage-layout/RouterEngine.json" "0x91728c8b9109a8f12b1d6af92664b723e109d56af73f4ea777a494d5aa37a7c7"
# Adapter registry production state. The stateless protocol Quoter/Executor contracts hold no
# persistent storage and are not pinned here.
check_layout "AdapterRegistry" "test/fixtures/storage-layout/AdapterRegistry.json" "0x74afdc3a318d88a881d5f321956cfb58b2f87f4cd5f9778cbfeb7e4d826d1937"
# Explicitly build test-only probes: forge inspect --no-cache resolves production sources only.
# Use isolated artifacts so the gate and its shell regression never replace release bytecode.
probe_artifacts="$(mktemp -d)"
trap 'rm -rf "$probe_artifacts"' EXIT
FOUNDRY_PROFILE=production forge build test/fixtures/router-storage/LayoutProbes.sol \
  test/fixtures/adapter-storage/RegistryLayoutProbe.sol \
  --extra-output storageLayout --offline --no-cache --out "$probe_artifacts" >/dev/null
check_layout "RouterLayoutProbe" "test/fixtures/storage-layout/RouterLayoutProbe.json" "0xff68eb7f5c8e3660f16ad7c5ceb00fba18764ad3651341b92a34be267194eb4f" \
  "$probe_artifacts/LayoutProbes.sol/RouterLayoutProbe.json"
check_layout "RegistryLayoutProbe" "test/fixtures/storage-layout/RegistryLayoutProbe.json" "0x29f97365830a7b0ee05e7209be15a9f9f7f49d0800964326681573c3ea434bb7" \
  "$probe_artifacts/RegistryLayoutProbe.sol/RegistryLayoutProbe.json"
