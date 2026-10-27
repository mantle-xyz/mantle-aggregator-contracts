#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly ROOT_DIR
readonly GATE="$ROOT_DIR/tools/check-contract-sizes.sh"
TEST_DIR="$(mktemp -d)"
readonly TEST_DIR
trap 'rm -rf "$TEST_DIR"' EXIT
readonly FIXTURE_ROOT="$TEST_DIR/artifacts"
readonly GATE_OUTPUT="$TEST_DIR/gate.out"

command -v jq >/dev/null || { echo "contract-size test: jq is required" >&2; exit 1; }

hex_bytes() {
  local size="$1"
  local digit="${2:-a}"
  printf '0x'
  printf '%*s' "$((size * 2))" '' | tr ' ' "$digit"
}

write_objects() {
  local source="$1"
  local contract="$2"
  local runtime="$3"
  local initcode="$4"
  local path="$FIXTURE_ROOT/$source/$contract.json"
  mkdir -p "$(dirname "$path")"
  jq -n \
    --arg runtime "$runtime" \
    --arg initcode "$initcode" \
    '{deployedBytecode:{object:$runtime},bytecode:{object:$initcode}}' >"$path"
}

write_artifact() {
  local source="$1"
  local contract="$2"
  local runtime_size="$3"
  local initcode_size="$4"
  write_objects "$source" "$contract" "$(hex_bytes "$runtime_size" a)" "$(hex_bytes "$initcode_size" b)"
}

write_valid_targets() {
  write_artifact MantleAggregator.sol MantleAggregator 12000 12500
  write_artifact AggregatorRouter.sol AggregatorRouter 13000 13500
  write_artifact RouterEngine.sol RouterEngine 14000 14500
  write_artifact AdapterRegistry.sol AdapterRegistry 2000 2500
  write_artifact MoeClassicAdapter.sol MoeClassicExecutor 2000 2500
  write_artifact MoeClassicAdapter.sol MoeClassicQuoter 2000 2500
  write_artifact MoeLBAdapter.sol MoeLBExecutor 2000 2500
  write_artifact MoeLBAdapter.sol MoeLBQuoter 2000 2500
  write_artifact V3Adapter.sol V3Executor 2000 2500
  write_artifact V3Adapter.sol V3Quoter 2000 2500
  write_artifact MantlePropAmmAdapter.sol MantlePropAmmExecutor 2000 2500
  write_artifact MantlePropAmmAdapter.sol MantlePropAmmQuoter 2000 2500
}

run_gate() {
  CONTRACT_SIZE_SKIP_BUILD=1 CONTRACT_SIZE_ARTIFACT_ROOT="$FIXTURE_ROOT" "$GATE"
}

expect_gate_failure() {
  local scenario="$1"
  local expected_message="$2"
  shift 2

  if "$@" >"$GATE_OUTPUT" 2>&1; then
    echo "contract-size test: gate accepted $scenario" >&2
    exit 1
  fi
  if ! grep -Fq -- "$expected_message" "$GATE_OUTPUT"; then
    echo "contract-size test: gate rejected $scenario for an unexpected reason:" >&2
    sed 's/^/  /' "$GATE_OUTPUT" >&2
    exit 1
  fi
}

write_valid_targets
# This is the regression: an unrelated test artifact may exceed EIP-170 without affecting the
# production-only gate.
write_artifact OversizedMock.sol OversizedMock 25041 26000

pass_output="$(run_gate)"
grep -q 'MantleAggregator runtime=12000' <<<"$pass_output" || {
  echo "contract-size test: MantleAggregator was not measured" >&2
  exit 1
}
for target in AdapterRegistry MoeClassicExecutor MoeClassicQuoter MoeLBExecutor MoeLBQuoter V3Executor V3Quoter \
  MantlePropAmmExecutor MantlePropAmmQuoter; do
  grep -q "$target runtime=2000" <<<"$pass_output" || {
    echo "contract-size test: $target was not measured" >&2
    exit 1
  }
done
if grep -q 'OversizedMock' <<<"$pass_output"; then
  echo "contract-size test: unrelated OversizedMock entered the production result" >&2
  exit 1
fi

# One byte under each limit is still accepted, which pins the boundary to the limit itself.
write_artifact MantleAggregator.sol MantleAggregator 24575 49151
boundary_output="$(run_gate)"
grep -q 'MantleAggregator runtime=24575 eip170Margin=1 initcode=49151 eip3860Margin=1' <<<"$boundary_output" || {
  echo "contract-size test: unexpected boundary result: $boundary_output" >&2
  exit 1
}

write_artifact MantleAggregator.sol MantleAggregator 24576 24000
expect_gate_failure "an oversized production runtime" \
  'MantleAggregator runtime 24576 is at or above EIP-170 limit 24576' run_gate

write_artifact MantleAggregator.sol MantleAggregator 23000 49152
expect_gate_failure "an oversized production initcode" \
  'MantleAggregator initcode 49152 is at or above EIP-3860 limit 49152' run_gate

# An empty or malformed object must never be read as a small contract.
write_objects MantleAggregator.sol MantleAggregator 0x "$(hex_bytes 32 b)"
expect_gate_failure "an empty production runtime" \
  'MantleAggregator runtime has no valid deployedBytecode object' run_gate

write_objects MantleAggregator.sol MantleAggregator "$(hex_bytes 32 a)" 0x6080604
expect_gate_failure "an odd-length production initcode" \
  'MantleAggregator initcode has no valid bytecode object' run_gate

rm -f "$FIXTURE_ROOT/MantleAggregator.sol/MantleAggregator.json"
expect_gate_failure "a missing production artifact" 'missing production artifact' run_gate

write_valid_targets
expect_gate_failure "a non-binary skip-build flag" 'CONTRACT_SIZE_SKIP_BUILD must be 0 or 1' \
  env CONTRACT_SIZE_SKIP_BUILD=yes CONTRACT_SIZE_ARTIFACT_ROOT="$FIXTURE_ROOT" "$GATE"

# A warm compiler cache and an empty output directory must still recreate artifacts. The fake Forge
# behaves like the problematic cache hit unless --force is present, and records the exact arguments
# and the profile it was invoked under.
readonly FAKE_BIN="$TEST_DIR/bin"
readonly CLEAN_OUTPUT="$TEST_DIR/clean-output"
mkdir -p "$FAKE_BIN" "$CLEAN_OUTPUT"
cat >"$FAKE_BIN/forge" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >"$CONTRACT_SIZE_FAKE_ARGS"
printf '%s\n' "${FOUNDRY_PROFILE:-}" >"$CONTRACT_SIZE_FAKE_PROFILE"
if [[ "${CONTRACT_SIZE_FAKE_FAIL:-0}" != 0 ]]; then
  echo "fake forge: compilation failed" >&2
  exit 1
fi
case " $* " in
  *" --force "*) ;;
  *) echo "fake forge: refusing to reuse a cached build" >&2; exit 42 ;;
esac
for source in MantleAggregator.sol AggregatorRouter.sol RouterEngine.sol AdapterRegistry.sol \
  MoeClassicAdapter.sol MoeLBAdapter.sol V3Adapter.sol MantlePropAmmAdapter.sol; do
  cp -R "$CONTRACT_SIZE_FAKE_SOURCE/$source" "$CONTRACT_SIZE_ARTIFACT_ROOT"/
done
EOF
chmod +x "$FAKE_BIN/forge"

run_built_gate() {
  local fake_fail="${1:-0}"
  PATH="$FAKE_BIN:$PATH" \
    FOUNDRY_PROFILE=default \
    CONTRACT_SIZE_SKIP_BUILD=0 \
    CONTRACT_SIZE_ARTIFACT_ROOT="$CLEAN_OUTPUT" \
    CONTRACT_SIZE_FAKE_SOURCE="$FIXTURE_ROOT" \
    CONTRACT_SIZE_FAKE_ARGS="$TEST_DIR/forge.args" \
    CONTRACT_SIZE_FAKE_PROFILE="$TEST_DIR/forge.profile" \
    CONTRACT_SIZE_FAKE_FAIL="$fake_fail" \
    "$GATE"
}

clean_output="$(run_built_gate 0)"
grep -qx 'build --offline --quiet --force' "$TEST_DIR/forge.args" || {
  echo "contract-size test: unexpected Forge arguments: $(cat "$TEST_DIR/forge.args")" >&2
  exit 1
}
grep -qx 'production' "$TEST_DIR/forge.profile" || {
  echo "contract-size test: gate built under profile $(cat "$TEST_DIR/forge.profile"), not production" >&2
  exit 1
}
grep -q 'MantleAggregator runtime=12000' <<<"$clean_output" || {
  echo "contract-size test: rebuilt MantleAggregator was not measured" >&2
  exit 1
}

# The previous run left valid artifacts behind. A failed rebuild must stop the gate instead of
# letting it measure those stale artifacts.
expect_gate_failure "a failed production rebuild over stale artifacts" 'fake forge: compilation failed' \
  run_built_gate 1

echo "contract-size artifact isolation: PASS"
