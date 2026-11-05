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
# Like real Forge, artifacts carry the AST only when the build asks for it.
if [[ " $* " != *" --ast "* ]]; then
  find out-production -name '*.json' | while IFS= read -r artifact; do
    jq 'del(.ast)' "$artifact" >"$artifact.tmp" && mv "$artifact.tmp" "$artifact"
  done
fi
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
      "compilationTarget": {"src/router/AggregatorRouter.sol": "AggregatorRouter"},
      "evmVersion": "prague",
      "libraries": {},
      "metadata": {"appendCBOR": false, "bytecodeHash": "none"},
      "optimizer": {"enabled": true, "runs": 200},
      "remappings": [],
      "viaIR": true
    }
  },
  "ast": {
    "absolutePath": "src/router/AggregatorRouter.sol",
    "nodeType": "SourceUnit",
    "nodes": [{"nodeType": "ContractDefinition", "name": "AggregatorRouter", "contractKind": "contract", "abstract": false}]
  }
}
EOF

# Every production target other than AggregatorRouter, as source:contract. Together with
# AggregatorRouter, the artifact the single-setting cases edit, these are exactly the targets the
# gate must check.
TARGETS=(
  src/engine/RouterEngine.sol:RouterEngine
  src/adapter/AdapterRegistry.sol:AdapterRegistry
  src/adapter/MoeClassicAdapter.sol:MoeClassicExecutor
  src/adapter/MoeClassicAdapter.sol:MoeClassicQuoter
  src/adapter/MoeLBAdapter.sol:MoeLBExecutor
  src/adapter/MoeLBAdapter.sol:MoeLBQuoter
  src/adapter/V3Adapter.sol:V3Executor
  src/adapter/V3Adapter.sol:V3Quoter
  src/adapter/MantlePropAmmAdapter.sol:MantlePropAmmExecutor
  src/adapter/MantlePropAmmAdapter.sol:MantlePropAmmQuoter
)
readonly TARGETS

# Writes one valid artifact whose compilation target and AST declare the given contract.
write_artifact() {
  local name="$1" source="$2" contract="$3" kind="$4" abstract="$5"
  mkdir -p "$OUTPUTS/$name/${source##*/}"
  jq --arg source "$source" --arg contract "$contract" --arg kind "$kind" --argjson abstract "$abstract" \
    '.metadata.settings.compilationTarget = {($source): $contract}
      | .ast = {absolutePath: $source, nodeType: "SourceUnit",
          nodes: [{nodeType: "ContractDefinition", name: $contract, contractKind: $kind, abstract: $abstract}]}' \
    "$TEST_DIR/artifact.json" >"$OUTPUTS/$name/${source##*/}/$contract.json"
}

# Writes outputs/<name>/AggregatorRouter.sol/AggregatorRouter.json from the valid artifact after a
# jq edit, plus a valid artifact for every other target; an empty edit leaves the artifact set empty.
write_output() {
  local name="$1"
  local edit="$2"
  local dir="$OUTPUTS/$name/AggregatorRouter.sol"
  mkdir -p "$dir"
  [[ -n "$edit" ]] || return 0
  jq "$edit" "$TEST_DIR/artifact.json" >"$dir/AggregatorRouter.json"
  local target
  for target in "${TARGETS[@]}"; do
    write_artifact "$name" "${target%%:*}" "${target##*:}" contract false
  done
  # Artifacts the completeness check must ignore: a concrete contract outside src/, and an abstract
  # contract, an interface and a library under src/.
  write_artifact "$name" test/mocks/MockToken.sol MockToken contract false
  write_artifact "$name" src/adapter/AdapterBase.sol AdapterBase contract true
  write_artifact "$name" src/interfaces/IProtocolAdapter.sol IProtocolQuoter interface false
  write_artifact "$name" src/engine/libraries/StepContext.sol StepContext library false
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
for target in src/router/AggregatorRouter.sol:AggregatorRouter "${TARGETS[@]}"; do
  source="${target%%:*}"
  contract="${target##*:}"
  grep -Fq "release-artifact gate: $contract OK (out-production/${source##*/}/$contract.json)" \
    "$BUILD_OUTPUT" || {
    echo "release-artifact test: $contract was not verified:" >&2
    sed 's/^/  /' "$BUILD_OUTPUT" >&2
    exit 1
  }
done
grep -Fq 'release-artifact gate: target list covers every concrete contract under src/' "$BUILD_OUTPUT" || {
  echo "release-artifact test: the target list was not checked for completeness:" >&2
  sed 's/^/  /' "$BUILD_OUTPUT" >&2
  exit 1
}
# The release build is always a forced, offline, production-profile build with ASTs, whatever the
# caller set.
grep -Fx 'build --offline --force --ast FOUNDRY_PROFILE=production' "$FORGE_LOG" >/dev/null || {
  echo "release-artifact test: unexpected Forge invocation:" >&2
  sed 's/^/  /' "$FORGE_LOG" >&2
  exit 1
}

write_output missing ''
expect_build_failure "a build without the production artifact" \
  "missing production artifact out-production/AggregatorRouter.sol/AggregatorRouter.json" run_build missing

write_output suffixed '.'
jq '.metadata.settings.viaIR = true' "$TEST_DIR/artifact.json" \
  >"$OUTPUTS/suffixed/AggregatorRouter.sol/AggregatorRouter.via-ir.json"
expect_build_failure "a second, profile-suffixed artifact" \
  "AggregatorRouter has a profile-suffixed artifact out-production/AggregatorRouter.sol/AggregatorRouter.via-ir.json" \
  run_build suffixed

write_output wrong-target '.metadata.settings.compilationTarget = {"test/mocks/AggregatorRouter.sol": "AggregatorRouter"}'
expect_build_failure "an artifact compiled from another source" \
  'AggregatorRouter compilation target is {"test/mocks/AggregatorRouter.sol":"AggregatorRouter"}, expected {"src/router/AggregatorRouter.sol":"AggregatorRouter"}' \
  run_build wrong-target

write_output compiler '.metadata.compiler.version = "0.8.30+commit.73712a01"'
expect_build_failure "another compiler" \
  'AggregatorRouter compiler is "0.8.30+commit.73712a01", expected "0.8.28+commit.7893614a"' run_build compiler

write_output optimizer '.metadata.settings.optimizer.runs = 10000'
expect_build_failure "other optimizer runs" \
  'AggregatorRouter optimizer is {"enabled":true,"runs":10000}, expected {"enabled":true,"runs":200}' \
  run_build optimizer

write_output legacy-pipeline 'del(.metadata.settings.viaIR)'
expect_build_failure "an artifact from the legacy pipeline" "AggregatorRouter via-IR is false, expected true" \
  run_build legacy-pipeline

write_output evm '.metadata.settings.evmVersion = "cancun"'
expect_build_failure "another EVM version" \
  'AggregatorRouter EVM version is "cancun", expected "prague"' run_build evm

write_output metadata-hash '.metadata.settings.metadata.bytecodeHash = "ipfs"'
expect_build_failure "a metadata hash in the bytecode" \
  'AggregatorRouter bytecode metadata is {"appendCBOR":false,"bytecodeHash":"ipfs"}, expected {"appendCBOR":false,"bytecodeHash":"none"}' \
  run_build metadata-hash

write_output cbor '.metadata.settings.metadata.appendCBOR = true'
expect_build_failure "appended CBOR metadata" \
  'AggregatorRouter bytecode metadata is {"appendCBOR":true,"bytecodeHash":"none"}, expected {"appendCBOR":false,"bytecodeHash":"none"}' \
  run_build cbor

write_output not-json '.'
printf '%s\n' 'not an artifact' >"$OUTPUTS/not-json/AggregatorRouter.sol/AggregatorRouter.json"
expect_build_failure "an unreadable artifact" "unreadable production artifact" run_build not-json

# A valid build leaves artifacts behind in the scratch checkout. A failed compilation must stop the
# release instead of verifying those stale artifacts.
run_build valid >/dev/null
expect_build_failure "a failed production build over stale artifacts" "fake forge: compilation failed" \
  run_build valid 1
test -s "$FIXTURE_ROOT/out-production/AggregatorRouter.sol/AggregatorRouter.json" || {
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

# Completeness comes from the compiler's AST, so no declaration style can hide a concrete contract.
# A real source declares two concrete contracts with a comment and a line break between the keyword
# and the name, next to an abstract contract, an interface and a library. Its compiled artifacts are
# added to an otherwise valid release.
review_project="$TEST_DIR/review-project"
mkdir -p "$review_project/src/adapter"
printf '%s\n' '[profile.default]' 'src = "src"' 'solc_version = "0.8.28"' 'offline = true' \
  >"$review_project/foundry.toml"
cat >"$review_project/src/adapter/UnlistedReviewContract.sol" <<'SOL'
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

abstract contract /* decoy */ ReviewBase {}

interface /* decoy */ IReview {}

library /* decoy */ ReviewLib {}

contract /* deployment target */ UnlistedReviewContract is ReviewBase {}

contract
    UnlistedSplitContract {}
SOL
(cd "$review_project" && FOUNDRY_PROFILE=default forge build --offline --ast >/dev/null) || {
  echo "release-artifact test: the review source did not compile" >&2
  exit 1
}
cp -R "$OUTPUTS/valid" "$OUTPUTS/unlisted"
cp -R "$review_project/out/UnlistedReviewContract.sol" "$OUTPUTS/unlisted/"
expect_build_failure "a concrete contract declared with a comment and missing from the target list" \
  "not checked: src/adapter/UnlistedReviewContract.sol:UnlistedReviewContract" run_build unlisted
grep -Fq 'not checked: src/adapter/UnlistedReviewContract.sol:UnlistedSplitContract' "$BUILD_OUTPUT" || {
  echo "release-artifact test: a concrete contract declared across lines was not reported:" >&2
  sed 's/^/  /' "$BUILD_OUTPUT" >&2
  exit 1
}
if grep -Eq 'ReviewBase|IReview|ReviewLib' "$BUILD_OUTPUT"; then
  echo "release-artifact test: an abstract contract, interface or library was reported as a target:" >&2
  sed 's/^/  /' "$BUILD_OUTPUT" >&2
  exit 1
fi

# Missing ASTs fail closed rather than shrinking the set of contracts to compare: first for one src/
# artifact, then for a build that no longer requests ASTs at all.
cp -R "$OUTPUTS/valid" "$OUTPUTS/no-ast"
jq 'del(.ast)' "$OUTPUTS/valid/AdapterRegistry.sol/AdapterRegistry.json" \
  >"$OUTPUTS/no-ast/AdapterRegistry.sol/AdapterRegistry.json"
expect_build_failure "a production artifact without an AST" \
  "production artifact without an AST: src/adapter/AdapterRegistry.sol" run_build no-ast
sed 's/forge build --offline --force --ast$/forge build --offline --force/' \
  "$ROOT_DIR/tools/build-release-artifacts.sh" >"$FIXTURE_SCRIPT"
if grep -Fq -- '--force --ast' "$FIXTURE_SCRIPT"; then
  echo "release-artifact test: could not remove --ast from the gate copy" >&2
  exit 1
fi
expect_build_failure "a release build without ASTs" "production artifact without an AST" run_build valid
cp "$ROOT_DIR/tools/build-release-artifacts.sh" "$FIXTURE_SCRIPT"

echo "release-artifact build: PASS"
