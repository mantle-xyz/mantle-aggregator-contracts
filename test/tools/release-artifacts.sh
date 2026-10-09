#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly ROOT_DIR
TEST_DIR="$(mktemp -d)"
readonly TEST_DIR
trap 'rm -rf "$TEST_DIR"' EXIT
# The script under test runs from a scratch checkout, so its out-production is never the real one.
readonly FIXTURE_ROOT="$TEST_DIR/repo"
readonly FIXTURE_SCRIPT="$FIXTURE_ROOT/tools/build-release-artifacts.sh"
readonly FAKE_BIN="$TEST_DIR/bin"
readonly OUTPUTS="$TEST_DIR/outputs"
readonly FORGE_LOG="$TEST_DIR/forge.log"
readonly BUILD_OUTPUT="$TEST_DIR/build.out"

command -v jq >/dev/null || { echo "release-artifact test: jq is required" >&2; exit 1; }

mkdir -p "$FIXTURE_ROOT/tools" "$FAKE_BIN" "$OUTPUTS"
cp "$ROOT_DIR/tools/build-release-artifacts.sh" "$FIXTURE_SCRIPT"

# The fake Forge clears the output like --force does, then emits whichever prepared artifact set
# the case selects. Without --force it behaves like a stale cache hit and refuses to build. A
# failing compilation leaves the previous output untouched.
cat >"$FAKE_BIN/forge" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s FOUNDRY_PROFILE=%s\n' "$*" "${FOUNDRY_PROFILE:-}" >>"$FAKE_FORGE_LOG"
if [[ "${FAKE_FORGE_FAIL:-0}" != 0 ]]; then
  echo "fake forge: compilation failed" >&2
  exit 1
fi
case " $* " in
  *" --force "*) rm -rf out-production cache-production ;;
  *) echo "fake forge: refusing to reuse a cached build" >&2; exit 42 ;;
esac
mkdir -p out-production
cp -R "$FAKE_FORGE_OUTPUT"/. out-production/
EOF
chmod +x "$FAKE_BIN/forge"

# A production artifact as solc records it for the reviewed pipeline.
cat >"$TEST_DIR/artifact.json" <<'EOF'
{
  "abi": [],
  "bytecode": {"object": "0x608080604052346013576003908160188239f35b5f80fdfe5f80fd"},
  "deployedBytecode": {"object": "0x5f80fd"},
  "metadata": {
    "compiler": {"version": "0.8.28+commit.7893614a"},
    "settings": {
      "compilationTarget": {"src/MantleAggregator.sol": "MantleAggregator"},
      "evmVersion": "prague",
      "libraries": {},
      "metadata": {"appendCBOR": false, "bytecodeHash": "none"},
      "optimizer": {"enabled": true, "runs": 200},
      "remappings": [],
      "viaIR": true
    }
  }
}
EOF

# Every production target other than MantleAggregator, as source:contract. Together with
# MantleAggregator these are exactly the targets the gate must check.
TARGETS=(
  src/router/AggregatorRouter.sol:AggregatorRouter
  src/engine/RouterEngine.sol:RouterEngine
  src/adapter/AdapterRegistry.sol:AdapterRegistry
  src/adapter/MoeClassicAdapter.sol:MoeClassicExecutor
  src/adapter/MoeClassicAdapter.sol:MoeClassicQuoter
  src/adapter/MoeLBAdapter.sol:MoeLBExecutor
  src/adapter/MoeLBAdapter.sol:MoeLBQuoter
  src/adapter/V3Adapter.sol:V3Executor
  src/adapter/V3Adapter.sol:V3Quoter
)
readonly TARGETS

# Writes outputs/<name>/MantleAggregator.sol/MantleAggregator.json from the valid artifact after a
# jq edit, plus a valid artifact for every other target; an empty edit leaves the artifact set empty.
write_output() {
  local name="$1"
  local edit="$2"
  local dir="$OUTPUTS/$name/MantleAggregator.sol"
  mkdir -p "$dir"
  [[ -n "$edit" ]] || return 0
  jq "$edit" "$TEST_DIR/artifact.json" >"$dir/MantleAggregator.json"
  local target contract source
  for target in "${TARGETS[@]}"; do
    source="${target%%:*}"
    contract="${target##*:}"
    mkdir -p "$OUTPUTS/$name/${source##*/}"
    jq --arg source "$source" --arg contract "$contract" \
      '.metadata.settings.compilationTarget = {($source): $contract}' \
      "$TEST_DIR/artifact.json" >"$OUTPUTS/$name/${source##*/}/$contract.json"
  done
}

run_build() {
  local output="$1"
  local forge_fails="${2:-0}"
  : >"$FORGE_LOG"
  FOUNDRY_PROFILE=default \
    FAKE_FORGE_LOG="$FORGE_LOG" \
    FAKE_FORGE_OUTPUT="$OUTPUTS/$output" \
    FAKE_FORGE_FAIL="$forge_fails" \
    PATH="$FAKE_BIN:$PATH" \
    "$FIXTURE_SCRIPT"
}

expect_build_failure() {
  local scenario="$1"
  local expected_message="$2"
  shift 2

  if "$@" >"$BUILD_OUTPUT" 2>&1; then
    echo "release-artifact test: build accepted $scenario" >&2
    exit 1
  fi
  if ! grep -Fq -- "$expected_message" "$BUILD_OUTPUT"; then
    echo "release-artifact test: build rejected $scenario for an unexpected reason:" >&2
    sed 's/^/  /' "$BUILD_OUTPUT" >&2
    exit 1
  fi
}

write_output valid '.'
run_build valid >"$BUILD_OUTPUT"
for target in src/MantleAggregator.sol:MantleAggregator "${TARGETS[@]}"; do
  source="${target%%:*}"
  contract="${target##*:}"
  grep -Fq "release-artifact gate: $contract OK (out-production/${source##*/}/$contract.json)" \
    "$BUILD_OUTPUT" || {
    echo "release-artifact test: $contract was not verified:" >&2
    sed 's/^/  /' "$BUILD_OUTPUT" >&2
    exit 1
  }
done
# The release build is always a forced, offline, production-profile build, whatever the caller set.
grep -Fx 'build --offline --force FOUNDRY_PROFILE=production' "$FORGE_LOG" >/dev/null || {
  echo "release-artifact test: unexpected Forge invocation:" >&2
  sed 's/^/  /' "$FORGE_LOG" >&2
  exit 1
}

write_output missing ''
expect_build_failure "a build without the production artifact" \
  "missing production artifact out-production/MantleAggregator.sol/MantleAggregator.json" run_build missing

write_output suffixed '.'
jq '.metadata.settings.viaIR = true' "$TEST_DIR/artifact.json" \
  >"$OUTPUTS/suffixed/MantleAggregator.sol/MantleAggregator.via-ir.json"
expect_build_failure "a second, profile-suffixed artifact" \
  "MantleAggregator has a profile-suffixed artifact out-production/MantleAggregator.sol/MantleAggregator.via-ir.json" \
  run_build suffixed

write_output wrong-target '.metadata.settings.compilationTarget = {"test/mocks/MantleAggregator.sol": "MantleAggregator"}'
expect_build_failure "an artifact compiled from another source" \
  'MantleAggregator compilation target is {"test/mocks/MantleAggregator.sol":"MantleAggregator"}, expected {"src/MantleAggregator.sol":"MantleAggregator"}' \
  run_build wrong-target

write_output compiler '.metadata.compiler.version = "0.8.30+commit.73712a01"'
expect_build_failure "another compiler" \
  'MantleAggregator compiler is "0.8.30+commit.73712a01", expected "0.8.28+commit.7893614a"' run_build compiler

write_output optimizer '.metadata.settings.optimizer.runs = 10000'
expect_build_failure "other optimizer runs" \
  'MantleAggregator optimizer is {"enabled":true,"runs":10000}, expected {"enabled":true,"runs":200}' \
  run_build optimizer

write_output legacy-pipeline 'del(.metadata.settings.viaIR)'
expect_build_failure "an artifact from the legacy pipeline" "MantleAggregator via-IR is false, expected true" \
  run_build legacy-pipeline

write_output evm '.metadata.settings.evmVersion = "cancun"'
expect_build_failure "another EVM version" \
  'MantleAggregator EVM version is "cancun", expected "prague"' run_build evm

write_output metadata-hash '.metadata.settings.metadata.bytecodeHash = "ipfs"'
expect_build_failure "a metadata hash in the bytecode" \
  'MantleAggregator bytecode metadata is {"appendCBOR":false,"bytecodeHash":"ipfs"}, expected {"appendCBOR":false,"bytecodeHash":"none"}' \
  run_build metadata-hash

write_output cbor '.metadata.settings.metadata.appendCBOR = true'
expect_build_failure "appended CBOR metadata" \
  'MantleAggregator bytecode metadata is {"appendCBOR":true,"bytecodeHash":"none"}, expected {"appendCBOR":false,"bytecodeHash":"none"}' \
  run_build cbor

write_output not-json '.'
printf '%s\n' 'not an artifact' >"$OUTPUTS/not-json/MantleAggregator.sol/MantleAggregator.json"
expect_build_failure "an unreadable artifact" "unreadable production artifact" run_build not-json

# A valid build leaves artifacts behind in the scratch checkout. A failed compilation must stop the
# release instead of verifying those stale artifacts.
run_build valid >/dev/null
expect_build_failure "a failed production build over stale artifacts" "fake forge: compilation failed" \
  run_build valid 1
test -s "$FIXTURE_ROOT/out-production/MantleAggregator.sol/MantleAggregator.json" || {
  echo "release-artifact test: the failed-build case ran without stale artifacts present" >&2
  exit 1
}

# Each target is checked on its own: a missing artifact or drifted compiler settings for any one of
# them must stop the release while every other target stays valid. A target dropped from the gate
# would let both cases through.
for target in "${TARGETS[@]}"; do
  source="${target%%:*}"
  contract="${target##*:}"
  artifact="${source##*/}/$contract.json"
  cp -R "$OUTPUTS/valid" "$OUTPUTS/missing-$contract"
  rm "$OUTPUTS/missing-$contract/$artifact"
  expect_build_failure "a build without the $contract artifact" \
    "missing production artifact out-production/$artifact" run_build "missing-$contract"
  cp -R "$OUTPUTS/valid" "$OUTPUTS/drift-$contract"
  jq '.metadata.settings.optimizer.runs = 10000' "$OUTPUTS/valid/$artifact" >"$OUTPUTS/drift-$contract/$artifact"
  expect_build_failure "drifted compiler settings for $contract" \
    "$contract optimizer is {\"enabled\":true,\"runs\":10000}, expected {\"enabled\":true,\"runs\":200}" \
    run_build "drift-$contract"
done

# The gate must list exactly the concrete contracts under src/, so a new production contract cannot
# ship without its pipeline check, and the list above must match the gate.
gate_targets="$(sed -nE 's/^check_release_artifact ([^ ]+) ([A-Za-z0-9_]+)$/\1:\2/p' \
  "$ROOT_DIR/tools/build-release-artifacts.sh" | sort)"
source_targets="$(cd "$ROOT_DIR" && grep -rE '^contract [A-Za-z0-9_]+' src --include='*.sol' \
  | sed -E 's/^([^:]+):contract ([A-Za-z0-9_]+).*/\1:\2/' | sort)"
expected_targets="$(printf '%s\n' src/MantleAggregator.sol:MantleAggregator "${TARGETS[@]}" | sort)"
[[ "$gate_targets" == "$source_targets" && "$gate_targets" == "$expected_targets" ]] || {
  echo "release-artifact test: the gate, this test and the concrete contracts under src/ disagree:" >&2
  echo "  gate:     $(tr '\n' ' ' <<<"$gate_targets")" >&2
  echo "  src:      $(tr '\n' ' ' <<<"$source_targets")" >&2
  echo "  expected: $(tr '\n' ' ' <<<"$expected_targets")" >&2
  exit 1
}

echo "release-artifact build: PASS"
