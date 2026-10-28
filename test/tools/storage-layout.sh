#!/usr/bin/env bash
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
test_dir="$(mktemp -d)"
test_dir="$(cd "$test_dir" && pwd -P)"
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/layouts"

command -v jq >/dev/null || { echo "storage-layout test: jq is required" >&2; exit 1; }
command -v cast >/dev/null || { echo "storage-layout test: cast is required" >&2; exit 1; }

cat >"$test_dir/bin/forge" <<'MOCK_FORGE'
#!/usr/bin/env bash
set -euo pipefail

printf '%s FOUNDRY_PROFILE=%s\n' "$*" "${FOUNDRY_PROFILE:-}" >>"$FORGE_CALL_LOG"
if [[ "${MOCK_FORGE_FAIL:-0}" != 0 ]]; then
  echo "mock forge: compilation failed" >&2
  exit 1
fi
if [[ "$1" == build ]]; then
  output="${@: -1}"
  mkdir -p "$output/LayoutProbes.sol"
  for contract in RouterLayoutProbe; do
    if [[ "${MOCK_ROUTER_DRIFT:-0}" == 1 && "$contract" == RouterLayoutProbe ]]; then
      jq '.types |= with_entries(if (.value.label // "") == "struct AggregatorRouter.RouterStorage" then .value.members[0].offset = 1 else . end)
        | {storageLayout: .}' "$ROUTER_LAYOUT_FIXTURE_ROOT/$contract.json" >"$output/LayoutProbes.sol/$contract.json"
    else
      jq '{storageLayout: .}' "$ROUTER_LAYOUT_FIXTURE_ROOT/$contract.json" >"$output/LayoutProbes.sol/$contract.json"
    fi
  done
  # The registry probe is emitted only when the gate asks for it, so dropping it from the build fails.
  if [[ " $* " == *" test/fixtures/adapter-storage/RegistryLayoutProbe.sol "* ]]; then
    mkdir -p "$output/RegistryLayoutProbe.sol"
    if [[ "${MOCK_REGISTRY_DRIFT:-0}" == 1 ]]; then
      jq '.types["t_struct(AdapterEntry)_storage"].members |= map(if .label == "enabled" then .offset = 26 else . end)
        | {storageLayout: .}' "$ROUTER_LAYOUT_FIXTURE_ROOT/RegistryLayoutProbe.json" \
        >"$output/RegistryLayoutProbe.sol/RegistryLayoutProbe.json"
    else
      jq '{storageLayout: .}' "$ROUTER_LAYOUT_FIXTURE_ROOT/RegistryLayoutProbe.json" \
        >"$output/RegistryLayoutProbe.sol/RegistryLayoutProbe.json"
    fi
  fi
  exit 0
fi
if [[ "$2" == src/engine/RouterEngine.sol:RouterEngine && "${MOCK_ENGINE_STATE:-0}" == 1 ]]; then
  jq '.storage += [{label: "_extra", offset: 0, slot: "0", type: "t_address"}]
    | .types["t_address"] = {encoding: "inplace", label: "address", numberOfBytes: "20"}' \
    "$ROUTER_LAYOUT_FIXTURE_ROOT/RouterEngine.json"
  exit 0
fi
if [[ "$2" == src/adapter/AdapterRegistry.sol:AdapterRegistry && "${MOCK_REGISTRY_STATE:-0}" == 1 ]]; then
  # A plain state variable outside the ERC-7201 namespace.
  jq '.storage += [{label: "_extra", offset: 0, slot: "0", type: "t_address"}]
    | .types["t_address"] = {encoding: "inplace", label: "address", numberOfBytes: "20"}' \
    "$ROUTER_LAYOUT_FIXTURE_ROOT/AdapterRegistry.json"
  exit 0
fi
# AggregatorRouter keeps its state in an ERC-7201 namespace, so its ordinary layout is empty; it is
# the target whose compiled layout each case replaces.
if [[ "$2" != src/router/AggregatorRouter.sol:AggregatorRouter ]]; then
  cat "$ROUTER_LAYOUT_FIXTURE_ROOT/${2##*:}.json"
  exit 0
fi
cat "$MOCK_LAYOUT"
MOCK_FORGE
chmod +x "$test_dir/bin/forge"

# The caller's profile is deliberately not production: the gate has to select it itself.
run_gate() {
  local gate="$1"
  local layout="$2"
  local forge_fails="${3:-0}"
  : >"$test_dir/forge-calls.log"
  FOUNDRY_PROFILE=default FORGE_CALL_LOG="$test_dir/forge-calls.log" MOCK_LAYOUT="$layout" \
    ROUTER_LAYOUT_FIXTURE_ROOT="$repo_root/test/fixtures/storage-layout" MOCK_FORGE_FAIL="$forge_fails" PATH="$test_dir/bin:$PATH" "$gate"
}

expect_gate_failure() {
  local scenario="$1"
  local expected_message="$2"
  shift 2

  if "$@" >"$test_dir/gate.out" 2>&1; then
    printf 'storage-layout gate accepted %s\n' "$scenario" >&2
    exit 1
  fi
  if ! grep -Fq -- "$expected_message" "$test_dir/gate.out"; then
    printf 'storage-layout gate rejected %s for an unexpected reason:\n' "$scenario" >&2
    sed 's/^/  /' "$test_dir/gate.out" >&2
    exit 1
  fi
}

# What Forge prints for the current AggregatorRouter, whose state lives in its ERC-7201 namespace.
printf '%s\n' '{"storage":[],"types":{}}' >"$test_dir/layouts/empty.json"

# A solc-shaped layout with state: an address, a packed struct, and a mapping of that struct. AST
# ids appear both as astId fields and inside the struct's type id, exactly as the compiler emits.
cat >"$test_dir/layouts/stateful.json" <<'LAYOUT'
{
  "storage": [
    {"astId": 3, "contract": "src/router/AggregatorRouter.sol:AggregatorRouter", "label": "_owner", "offset": 0, "slot": "0", "type": "t_address"},
    {"astId": 12, "contract": "src/router/AggregatorRouter.sol:AggregatorRouter", "label": "_config", "offset": 0, "slot": "1", "type": "t_struct(Config)9_storage"},
    {"astId": 17, "contract": "src/router/AggregatorRouter.sol:AggregatorRouter", "label": "_configs", "offset": 0, "slot": "2", "type": "t_mapping(t_address,t_struct(Config)9_storage)"}
  ],
  "types": {
    "t_address": {"encoding": "inplace", "label": "address", "numberOfBytes": "20"},
    "t_bool": {"encoding": "inplace", "label": "bool", "numberOfBytes": "1"},
    "t_mapping(t_address,t_struct(Config)9_storage)": {"encoding": "mapping", "key": "t_address", "label": "mapping(address => struct AggregatorRouter.Config)", "numberOfBytes": "32", "value": "t_struct(Config)9_storage"},
    "t_struct(Config)9_storage": {"encoding": "inplace", "label": "struct AggregatorRouter.Config", "members": [
      {"astId": 5, "contract": "src/router/AggregatorRouter.sol:AggregatorRouter", "label": "fee", "offset": 0, "slot": "0", "type": "t_uint96"},
      {"astId": 8, "contract": "src/router/AggregatorRouter.sol:AggregatorRouter", "label": "paused", "offset": 12, "slot": "0", "type": "t_bool"}
    ], "numberOfBytes": "32"},
    "t_uint96": {"encoding": "inplace", "label": "uint96", "numberOfBytes": "12"}
  }
}
LAYOUT

# The reviewed fixture a developer commits for that layout: no astId/contract, no AST ids in type ids.
cat >"$test_dir/stateful-fixture.json" <<'FIXTURE'
{
  "contract": "AggregatorRouter",
  "source": "src/router/AggregatorRouter.sol",
  "storage": [
    {"label": "_owner", "offset": 0, "slot": "0", "type": "t_address"},
    {"label": "_config", "offset": 0, "slot": "1", "type": "t_struct(Config)_storage"},
    {"label": "_configs", "offset": 0, "slot": "2", "type": "t_mapping(t_address,t_struct(Config)_storage)"}
  ],
  "types": {
    "t_address": {"encoding": "inplace", "label": "address", "numberOfBytes": "20"},
    "t_bool": {"encoding": "inplace", "label": "bool", "numberOfBytes": "1"},
    "t_mapping(t_address,t_struct(Config)_storage)": {"encoding": "mapping", "key": "t_address", "label": "mapping(address => struct AggregatorRouter.Config)", "numberOfBytes": "32", "value": "t_struct(Config)_storage"},
    "t_struct(Config)_storage": {"encoding": "inplace", "label": "struct AggregatorRouter.Config", "members": [
      {"label": "fee", "offset": 0, "slot": "0", "type": "t_uint96"},
      {"label": "paused", "offset": 12, "slot": "0", "type": "t_bool"}
    ], "numberOfBytes": "32"},
    "t_uint96": {"encoding": "inplace", "label": "uint96", "numberOfBytes": "12"}
  }
}
FIXTURE

# An unrelated declaration earlier in the compilation renumbers every AST id, including the one in
# the struct's type id. Slots, offsets, and types are untouched.
jq 'tojson | gsub("\\(Config\\)9_"; "(Config)23_") | fromjson
  | walk(if type == "object" and has("astId") then .astId += 40 else . end)' \
  "$test_dir/layouts/stateful.json" >"$test_dir/layouts/renumbered.json"
# Real drifts: struct fields swapped (repacked), a variable moved one slot, and a second struct
# named Config whose type id would collapse into the first once AST ids are stripped.
jq '.types["t_struct(Config)9_storage"].members |= [(.[1] | .offset = 0), (.[0] | .offset = 1)]' \
  "$test_dir/layouts/stateful.json" >"$test_dir/layouts/members-swapped.json"
jq '.storage[2].slot = "3"' "$test_dir/layouts/stateful.json" >"$test_dir/layouts/slot-moved.json"
jq '.types["t_struct(Config)40_storage"] = .types["t_struct(Config)9_storage"]
  | .storage += [{astId: 44, contract: "src/router/AggregatorRouter.sol:AggregatorRouter", label: "_shadow",
      offset: 0, slot: "3", type: "t_struct(Config)40_storage"}]' \
  "$test_dir/layouts/stateful.json" >"$test_dir/layouts/same-name-types.json"

gate="$repo_root/tools/check-storage-layout.sh"

run_gate "$gate" "$test_dir/layouts/empty.json" >"$test_dir/gate.out" \
  || { printf 'storage-layout gate rejected the committed empty AggregatorRouter layout\n' >&2; exit 1; }
grep -Fx 'inspect src/router/AggregatorRouter.sol:AggregatorRouter storage-layout --json --offline --no-cache FOUNDRY_PROFILE=production' \
  "$test_dir/forge-calls.log" >/dev/null \
  || { printf 'storage-layout gate did not inspect the production AggregatorRouter layout\n' >&2; exit 1; }
grep -Fx 'inspect src/adapter/AdapterRegistry.sol:AdapterRegistry storage-layout --json --offline --no-cache FOUNDRY_PROFILE=production' \
  "$test_dir/forge-calls.log" >/dev/null \
  || { printf 'storage-layout gate did not inspect the production AdapterRegistry layout\n' >&2; exit 1; }
# Every pinned target must report, so a check_layout line dropped from the gate fails here.
for target in AggregatorRouter RouterEngine AdapterRegistry RouterLayoutProbe RegistryLayoutProbe; do
  grep -Fq "storage-layout gate: $target OK (" "$test_dir/gate.out" \
    || { printf 'storage-layout gate did not check %s\n' "$target" >&2; exit 1; }
done

MOCK_ENGINE_STATE=1 expect_gate_failure "a persistent business field added to immutable RouterEngine" \
  "RouterEngine must not use persistent storage" run_gate "$gate" "$test_dir/layouts/empty.json"
MOCK_REGISTRY_STATE=1 expect_gate_failure "a plain state variable added to AdapterRegistry" \
  "AdapterRegistry storage layout changed" run_gate "$gate" "$test_dir/layouts/empty.json"
MOCK_REGISTRY_DRIFT=1 expect_gate_failure "a repacked AdapterEntry in the registry namespace" \
  "RegistryLayoutProbe storage layout changed" run_gate "$gate" "$test_dir/layouts/empty.json"

expect_gate_failure "a plain state variable added to AggregatorRouter" \
  "AggregatorRouter storage layout changed" run_gate "$gate" "$test_dir/layouts/stateful.json"
printf '%s\n' 'Error: Compiler run failed' >"$test_dir/layouts/not-json.txt"
expect_gate_failure "a non-JSON storage layout" \
  "unreadable storage layout for AggregatorRouter" run_gate "$gate" "$test_dir/layouts/not-json.txt"
printf '%s\n' '{"storage":null,"types":{}}' >"$test_dir/layouts/no-storage.json"
expect_gate_failure "a layout without a storage array" \
  "unreadable storage layout for AggregatorRouter" run_gate "$gate" "$test_dir/layouts/no-storage.json"
expect_gate_failure "a failed storage-layout inspection" \
  "mock forge: compilation failed" run_gate "$gate" "$test_dir/layouts/empty.json" 1

# The remaining cases edit fixtures, so they run against a copy of the gate in a scratch repository.
fixture_root="$test_dir/repo"
fixture_gate="$fixture_root/tools/check-storage-layout.sh"
fixture="$fixture_root/test/fixtures/storage-layout/AggregatorRouter.json"
mkdir -p "$fixture_root/tools" "$fixture_root/src" "$(dirname "$fixture")"
cp "$gate" "$fixture_gate"
for module in router engine interfaces adapter; do
  cp -R "$repo_root/src/$module" "$fixture_root/src/$module"
done
mkdir -p "$fixture_root/test/fixtures/router-storage" "$fixture_root/test/fixtures/adapter-storage"
cp "$repo_root/test/fixtures/router-storage/LayoutProbes.sol" "$fixture_root/test/fixtures/router-storage/"
cp "$repo_root/test/fixtures/adapter-storage/RegistryLayoutProbe.sol" "$fixture_root/test/fixtures/adapter-storage/"
for contract in AggregatorRouter RouterEngine AdapterRegistry RouterLayoutProbe RegistryLayoutProbe; do
  cp "$repo_root/test/fixtures/storage-layout/$contract.json" "$fixture_root/test/fixtures/storage-layout/"
done

# Engine's zero-storage rule survives even a fixture/hash edit; it is an architecture invariant.
engine_fixture="$fixture_root/test/fixtures/storage-layout/RouterEngine.json"
engine_hash="$(jq -cS . "$engine_fixture" | cast keccak)"
jq '.storage += [{label: "_extra", offset: 0, slot: "0", type: "t_address"}]
  | .types["t_address"] = {encoding: "inplace", label: "address", numberOfBytes: "20"}' \
  "$repo_root/test/fixtures/storage-layout/RouterEngine.json" >"$engine_fixture"
changed_engine_hash="$(jq -cS . "$engine_fixture" | cast keccak)"
sed "s/$engine_hash/$changed_engine_hash/" "$gate" >"$fixture_gate"
MOCK_ENGINE_STATE=1 expect_gate_failure "persistent Engine state with matching fixture and pinned hash" \
  "RouterEngine must not use persistent storage" run_gate "$fixture_gate" "$test_dir/layouts/empty.json"
cp "$gate" "$fixture_gate"
cp "$repo_root/test/fixtures/storage-layout/RouterEngine.json" "$engine_fixture"

# Editing a registry fixture without its reviewed hash must fail, whichever of the two is edited.
registry_fixture="$fixture_root/test/fixtures/storage-layout/AdapterRegistry.json"
jq '.storage += [{label: "_extra", offset: 0, slot: "0", type: "t_address"}]' \
  "$repo_root/test/fixtures/storage-layout/AdapterRegistry.json" >"$registry_fixture"
expect_gate_failure "an AdapterRegistry fixture edited without its pinned hash" \
  "reviewed fixture changed for AdapterRegistry" run_gate "$fixture_gate" "$test_dir/layouts/empty.json"
cp "$repo_root/test/fixtures/storage-layout/AdapterRegistry.json" "$registry_fixture"
probe_fixture="$fixture_root/test/fixtures/storage-layout/RegistryLayoutProbe.json"
jq '.types["t_struct(AdapterEntry)_storage"].members |= map(if .label == "enabled" then .offset = 26 else . end)' \
  "$repo_root/test/fixtures/storage-layout/RegistryLayoutProbe.json" >"$probe_fixture"
expect_gate_failure "a RegistryLayoutProbe fixture edited without its pinned hash" \
  "reviewed fixture changed for RegistryLayoutProbe" run_gate "$fixture_gate" "$test_dir/layouts/empty.json"
cp "$repo_root/test/fixtures/storage-layout/RegistryLayoutProbe.json" "$probe_fixture"

# Editing the fixture alone, without the reviewed hash in the gate, must not accept new state.
cp "$test_dir/stateful-fixture.json" "$fixture"
expect_gate_failure "a fixture edited without its pinned hash" \
  "reviewed fixture changed for AggregatorRouter" run_gate "$fixture_gate" "$test_dir/layouts/stateful.json"

jq '.storage = {}' "$repo_root/test/fixtures/storage-layout/AggregatorRouter.json" >"$fixture"
expect_gate_failure "a malformed fixture" "malformed fixture" \
  run_gate "$fixture_gate" "$test_dir/layouts/empty.json"

cp "$repo_root/test/fixtures/storage-layout/AggregatorRouter.json" "$fixture"
rm "$fixture_root/src/router/AggregatorRouter.sol"
expect_gate_failure "a fixture whose source is gone" "missing source src/router/AggregatorRouter.sol" \
  run_gate "$fixture_gate" "$test_dir/layouts/empty.json"
cp "$repo_root/src/router/AggregatorRouter.sol" "$fixture_root/src/router/AggregatorRouter.sol"

# A reviewed layout change updates the fixture and the pinned hash together and is accepted.
committed_hash="$(jq -cS . "$repo_root/test/fixtures/storage-layout/AggregatorRouter.json" | cast keccak)"
reviewed_hash="$(jq -cS . "$test_dir/stateful-fixture.json" | cast keccak)"
sed "s/$committed_hash/$reviewed_hash/" "$gate" >"$fixture_gate"
grep -Fq "\"$reviewed_hash\"" "$fixture_gate" \
  || { printf 'storage-layout test could not pin the reviewed fixture hash\n' >&2; exit 1; }
chmod +x "$fixture_gate"
cp "$test_dir/stateful-fixture.json" "$fixture"

run_gate "$fixture_gate" "$test_dir/layouts/stateful.json" >/dev/null \
  || { printf 'storage-layout gate rejected a reviewed fixture and hash update\n' >&2; exit 1; }
run_gate "$fixture_gate" "$test_dir/layouts/renumbered.json" >/dev/null \
  || { printf 'storage-layout gate rejected a layout whose AST ids were only renumbered\n' >&2; exit 1; }

expect_gate_failure "swapped struct fields" "AggregatorRouter storage layout changed" \
  run_gate "$fixture_gate" "$test_dir/layouts/members-swapped.json"
expect_gate_failure "a variable moved to another slot" "AggregatorRouter storage layout changed" \
  run_gate "$fixture_gate" "$test_dir/layouts/slot-moved.json"
expect_gate_failure "two struct types with the same name" "two user-defined types with the same name" \
  run_gate "$fixture_gate" "$test_dir/layouts/same-name-types.json"

MOCK_ROUTER_DRIFT=1 expect_gate_failure "a moved Router namespaced field" "RouterLayoutProbe storage layout changed" \
  run_gate "$gate" "$test_dir/layouts/empty.json"
printf 'storage-layout shell regression: OK\n'
