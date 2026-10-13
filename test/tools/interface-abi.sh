#!/usr/bin/env bash
set -euo pipefail

repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
for tool in jq cast; do
  command -v "$tool" >/dev/null || { echo "interface-abi test: $tool is required" >&2; exit 1; }
done

contracts=(AggregatorRouter RouterEngine IAggregatorRouter IRouterEngine)
golden="$test_dir/golden"
scratch="$test_dir/repo"
mkdir -p "$golden/tools/abi" "$golden/test/fixtures/interface-abi" "$test_dir/bin"
cp "$repo_root/tools/check-interface-abi.sh" "$golden/tools/"
cp "$repo_root/tools/abi/compatibility.jq" "$golden/tools/abi/"

# Build solc-shaped artifacts from the committed ABI fixtures, without depending on a local build.
cat >"$test_dir/signatures.jq" <<'JQ'
def canonical_type:
  if (.type | startswith("tuple")) then
    "(" + ([.components[] | canonical_type] | join(",")) + ")" + (.type | ltrimstr("tuple"))
  else .type end;
.abi[] | select(.type == "function") |
.name + "(" + ([.inputs[] | canonical_type] | join(",")) + ")"
JQ
for contract in "${contracts[@]}"; do
  fixture="$repo_root/test/fixtures/interface-abi/$contract.json"
  source="$(jq -r .source "$fixture")"
  artifact="$golden/out-production/$contract.sol/$contract.json"
  mkdir -p "$golden/$(dirname "$source")" "$(dirname "$artifact")"
  cp "$repo_root/$source" "$golden/$source"
  cp "$fixture" "$golden/test/fixtures/interface-abi/"
  jq '{abi, methodIdentifiers: {}, metadata: {settings: {compilationTarget: {(.source): .contract}}}}' \
    "$fixture" >"$artifact"
  jq -r -f "$test_dir/signatures.jq" "$fixture" >"$test_dir/signatures.txt"
  while IFS= read -r signature; do
    selector="$(cast sig "$signature")"
    jq --arg signature "$signature" --arg selector "${selector#0x}" \
      '.methodIdentifiers[$signature] = $selector' "$artifact" >"$test_dir/updated.json"
    mv "$test_dir/updated.json" "$artifact"
  done <"$test_dir/signatures.txt"
done

cat >"$test_dir/bin/forge" <<'MOCK_FORGE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s FOUNDRY_PROFILE=%s\n' "$*" "${FOUNDRY_PROFILE:-}" >>"$FORGE_CALL_LOG"
if [[ "${MOCK_FORGE_FAIL:-0}" == 1 ]]; then
  echo 'mock forge: compilation failed' >&2
  exit 1
fi
output="${FOUNDRY_OUT:-out-production}"
while [[ "$#" -gt 0 ]]; do
  if [[ "$1" == --out ]]; then output="$2"; shift; fi
  shift
done
if [[ "${MOCK_FORGE_NO_OUTPUT:-0}" != 1 ]]; then
  mkdir -p "$output"
  cp -R "$MOCK_BUILD_OUTPUT/." "$output/"
fi
MOCK_FORGE
chmod +x "$test_dir/bin/forge"

reset_case() {
  rm -rf "$scratch"
  cp -R "$golden" "$scratch"
  : >"$test_dir/forge-calls.log"
}

run_gate() {
  (
    cd "$scratch"
    FOUNDRY_PROFILE=default INTERFACE_ABI_SKIP_BUILD="${TEST_SKIP_BUILD:-1}" \
      FORGE_CALL_LOG="$test_dir/forge-calls.log" MOCK_BUILD_OUTPUT="$golden/out-production" \
      PATH="$test_dir/bin:$PATH" bash tools/check-interface-abi.sh
  )
}

passed=0
expect_pass() {
  local scenario="$1"
  if ! run_gate >"$test_dir/gate.out" 2>&1; then
    printf 'interface-abi test: rejected %s:\n' "$scenario" >&2
    cat "$test_dir/gate.out" >&2
    exit 1
  fi
  passed=$((passed + 1))
}

expect_failure() {
  local scenario="$1" expected="${2:-interface-abi gate:}"
  if run_gate >"$test_dir/gate.out" 2>&1; then
    printf 'interface-abi test: accepted %s\n' "$scenario" >&2
    exit 1
  fi
  if ! grep -Fq -- "$expected" "$test_dir/gate.out"; then
    printf 'interface-abi test: rejected %s for an unexpected reason:\n' "$scenario" >&2
    cat "$test_dir/gate.out" >&2
    exit 1
  fi
  passed=$((passed + 1))
}

mutate() {
  local contract="$1" filter="$2"
  local artifact="$scratch/out-production/$contract.sol/$contract.json"
  jq "$filter" "$artifact" >"$test_dir/updated.json"
  mv "$test_dir/updated.json" "$artifact"
}

add_function() {
  local contract="$1" entry="$2" signature="$3"
  local selector
  selector="$(cast sig "$signature")"
  mutate "$contract" ".abi += [$entry] | .methodIdentifiers[\"$signature\"] = \"${selector#0x}\""
}

reset_case
expect_pass 'the reviewed Router and Engine ABIs'
for contract in "${contracts[@]}"; do
  grep -Fq "interface-abi gate: $contract OK (" "$test_dir/gate.out" \
    || { printf 'interface-abi test: gate skipped %s\n' "$contract" >&2; exit 1; }
done
for contract in AggregatorRouter RouterEngine; do
  grep -Fq "interface-abi gate: $contract implements I$contract" "$test_dir/gate.out" \
    || { printf 'interface-abi test: gate skipped I%s coverage\n' "$contract" >&2; exit 1; }
done
[[ ! -s "$test_dir/forge-calls.log" ]] || { echo 'interface-abi test: skip-build invoked forge' >&2; exit 1; }
reset_case
rm -rf "$scratch/out-production"
TEST_SKIP_BUILD=0 expect_pass 'a fresh production build'
grep -Fx 'build --offline --force --skip test --skip script --ast --out out-production FOUNDRY_PROFILE=production' \
  "$test_dir/forge-calls.log" >/dev/null \
  || { echo 'interface-abi test: gate did not force a production build' >&2; exit 1; }
reset_case
printf '%s\n' '{stale invalid artifact' >"$scratch/out-production/AggregatorRouter.sol/AggregatorRouter.json"
FOUNDRY_OUT=redirected-output TEST_SKIP_BUILD=0 expect_pass 'a fresh build overriding a redirected output environment'
[[ ! -e "$scratch/redirected-output" ]] \
  || { echo 'interface-abi test: build followed the redirected output environment' >&2; exit 1; }
reset_case
TEST_SKIP_BUILD=0 MOCK_FORGE_FAIL=1 expect_failure 'a compilation failure' 'mock forge: compilation failed'
reset_case
rm -rf "$scratch/out-production"
TEST_SKIP_BUILD=0 MOCK_FORGE_NO_OUTPUT=1 expect_failure 'a successful cached build with missing artifacts'
reset_case
TEST_SKIP_BUILD=yes expect_failure 'an invalid skip-build value'

reset_case
rm "$scratch/out-production/RouterEngine.sol/RouterEngine.json"
expect_failure 'a missing Engine artifact'
reset_case
printf '%s\n' '{bad json' >"$scratch/out-production/AggregatorRouter.sol/AggregatorRouter.json"
expect_failure 'a malformed artifact'
reset_case
mutate AggregatorRouter '.abi |= map(if .name == "swap" then del(.outputs) else . end)'
expect_failure 'a function without an output declaration' 'malformed ABI for AggregatorRouter'
reset_case
mutate AggregatorRouter '.abi |= map(if .name == "swap" then .inputs[0].components = null else . end)'
expect_failure 'a malformed nested tuple declaration' 'malformed ABI for AggregatorRouter'
for malformed_abi in 'null' '{}' '"invalid"'; do
  reset_case
  mutate AggregatorRouter ".abi = $malformed_abi"
  expect_failure "an ABI root of $malformed_abi" 'malformed ABI for AggregatorRouter'
done
reset_case
mutate AggregatorRouter 'del(.abi)'
expect_failure 'a missing ABI root' 'malformed ABI for AggregatorRouter'
reset_case
mutate AggregatorRouter '.abi |= map(if .name == "swap" then del(.inputs[0].components) else . end)'
expect_failure 'a tuple without components' 'malformed ABI for AggregatorRouter'
reset_case
mutate AggregatorRouter '.abi |= map(if .name == "swap" then .inputs[0].components[0].type = "uint257" else . end)'
expect_failure 'an invalid canonical parameter type' 'malformed ABI for AggregatorRouter'
reset_case
mutate AggregatorRouter '.abi |= map(if .type == "event" and (.inputs | length) > 0 then .inputs[0].indexed = "true" else . end)'
expect_failure 'a non-boolean event indexed flag' 'malformed ABI for AggregatorRouter'
reset_case
mutate AggregatorRouter '.metadata.settings.compilationTarget = {"src/Other.sol": "AggregatorRouter"}'
expect_failure 'an artifact compiled from another source' 'invalid artifact for AggregatorRouter'
reset_case
cp "$scratch/out-production/AggregatorRouter.sol/AggregatorRouter.json" \
  "$scratch/out-production/AggregatorRouter.sol/AggregatorRouter.production.json"
expect_failure 'an ambiguous profile-suffixed artifact' 'profile-suffixed artifact for AggregatorRouter'
reset_case
mutate RouterEngine 'del(.methodIdentifiers)'
expect_failure 'missing compiler method identifiers'
reset_case
mutate AggregatorRouter '.methodIdentifiers["swap()"] = "00000000"'
expect_failure 'method identifiers inconsistent with the ABI' 'method identifiers mismatch for AggregatorRouter'
reset_case
mutate AggregatorRouter '.abi += [.abi[] | select(.type == "function")][0:1]'
expect_failure 'duplicate canonical function signatures' 'malformed ABI for AggregatorRouter'
reset_case
add_function AggregatorRouter '{type:"function",name:"burn",inputs:[{name:"amount",type:"uint256"}],outputs:[],stateMutability:"nonpayable"}' 'burn(uint256)'
add_function AggregatorRouter '{type:"function",name:"collate_propagate_storage",inputs:[{name:"value",type:"bytes16"}],outputs:[],stateMutability:"nonpayable"}' 'collate_propagate_storage(bytes16)'
expect_failure 'two distinct functions with the same selector'

reset_case
for contract in "${contracts[@]}"; do
  mutate "$contract" '.abi |= reverse | .abi |= walk(if type == "object" and has("type") then .internalType = "changed compiler annotation" else . end) | .metadata.compiler.version = "unrelated metadata"'
done
mutate AggregatorRouter '.abi += [{type:"constructor",inputs:[{name:"deploymentOnly",type:"address"}],stateMutability:"nonpayable"}]'
expect_pass 'ABI reordering, constructors, and compiler-only annotation changes'
reset_case
add_function AggregatorRouter '{type:"function",name:"newSwapEntry",inputs:[{name:"route",type:"bytes"}],outputs:[],stateMutability:"payable"}' 'newSwapEntry(bytes)'
mutate AggregatorRouter '.abi += [{type:"event",name:"NewSwapEvent",inputs:[{name:"sender",type:"address",indexed:true}],anonymous:false},{type:"error",name:"NewSwapError",inputs:[{name:"code",type:"uint256"}]},{type:"fallback",stateMutability:"payable"}]'
expect_pass 'additive methods, events, errors, and fallback'

reset_case
# Both fields are uint256: the function selector is unchanged, but receipt decoding is not.
mutate AggregatorRouter '.abi |= map(if .type == "function" and .name == "swap" then .outputs[0].components |= map(if .name == "grossAmountOut" then .name = "netAmountOut" elif .name == "netAmountOut" then .name = "grossAmountOut" else . end) else . end)'
expect_failure 'gross and net receipt fields swapped without changing the selector' 'AggregatorRouter ABI changed'
reset_case
mutate AggregatorRouter '.abi |= map(if .type == "function" and .name == "swap" then .inputs[0].components[0].name = "renamedToken" else . end)'
expect_failure 'a renamed nested input component' 'AggregatorRouter ABI changed'
reset_case
mutate RouterEngine '.abi |= map(if .type == "function" and .stateMutability == "view" then .stateMutability = "pure" else . end)'
expect_failure 'a changed existing function mutability' 'RouterEngine ABI changed'
reset_case
mutate AggregatorRouter '.abi |= map(if .type == "event" and (.inputs | length) > 0 then .inputs[0].indexed = (.inputs[0].indexed | not) else . end)'
expect_failure 'changed event indexed flags' 'AggregatorRouter ABI changed'
reset_case
mutate AggregatorRouter '.abi |= map(if .type == "event" then .anonymous = (.anonymous | not) else . end)'
expect_failure 'changed event anonymity' 'AggregatorRouter ABI changed'
reset_case
mutate RouterEngine '.abi |= map(select(.type != "error"))'
expect_failure 'removed error definitions' 'RouterEngine ABI changed'
reset_case
mutate RouterEngine '.abi |= map(if .type == "error" and (.inputs | length) > 0 then .inputs[0].type = "bytes31" else . end)'
expect_failure 'a changed custom error parameter' 'RouterEngine ABI changed'
reset_case
mutate AggregatorRouter '.abi |= map(if .type == "receive" then .stateMutability = "nonpayable" else . end)'
expect_failure 'a nonpayable receive declaration'
reset_case
mutate AggregatorRouter '.abi |= map(select(.type != "receive"))'
expect_failure 'a removed receive entry' 'AggregatorRouter ABI changed'

# Current interfaces must be covered, even when their new entries are compatible with the baseline.
new_function='{type:"function",name:"newInterfaceView",inputs:[{name:"input",type:"uint256"}],outputs:[{name:"result",type:"uint256"}],stateMutability:"view"}'
reset_case
add_function IAggregatorRouter "$new_function" 'newInterfaceView(uint256)'
expect_failure 'a new interface function missing in its implementation' 'IAggregatorRouter is not implemented by AggregatorRouter'
add_function AggregatorRouter "${new_function//\"view\"/\"pure\"}" 'newInterfaceView(uint256)'
mutate AggregatorRouter '.abi |= map(if .name == "newInterfaceView" then .inputs[0].name = "renamedInput" | .outputs[0].name = "renamedOutput" else . end)'
expect_pass 'a new interface view implemented as pure with different parameter names'
mutate AggregatorRouter '.abi |= map(if .name == "newInterfaceView" then .outputs[0].type = "address" else . end)'
expect_failure 'a new interface method with incompatible return types' 'IAggregatorRouter is not implemented by AggregatorRouter'
reset_case
add_function IAggregatorRouter "${new_function//\"view\"/\"nonpayable\"}" 'newInterfaceView(uint256)'
add_function AggregatorRouter "$new_function" 'newInterfaceView(uint256)'
expect_pass 'a new interface nonpayable method implemented as view'

# Engine API additions need a deliberate architecture/baseline review, even when selector-compatible.
for signature in 'initialize()' 'upgradeToAndCall(address,bytes)' 'governance()' 'newEngineView()'; do
  reset_case
  case "$signature" in
    'upgradeToAndCall(address,bytes)') entry='{type:"function",name:"upgradeToAndCall",inputs:[{name:"implementation",type:"address"},{name:"data",type:"bytes"}],outputs:[],stateMutability:"payable"}' ;;
    'governance()') entry='{type:"function",name:"governance",inputs:[],outputs:[{name:"",type:"address"}],stateMutability:"view"}' ;;
    *) entry="{type:\"function\",name:\"${signature%()}\",inputs:[],outputs:[],stateMutability:\"nonpayable\"}" ;;
  esac
  add_function RouterEngine "$entry" "$signature"
  expect_failure "an unexpected Engine $signature entrypoint" 'RouterEngine immutable callable surface changed'
done
for entry_type in receive fallback; do
  reset_case
  mutate RouterEngine ".abi += [{type:\"$entry_type\",stateMutability:\"payable\"}]"
  expect_failure "an unexpected Engine $entry_type entrypoint" 'RouterEngine immutable callable surface changed'
done

reset_case
fixture="$scratch/test/fixtures/interface-abi/AggregatorRouter.json"
jq '.abi |= map(if .name == "swap" then .outputs[0].components[9].name = "silentlyChanged" else . end)' \
  "$fixture" >"$test_dir/updated.json"
mv "$test_dir/updated.json" "$fixture"
expect_failure 'an unreviewed baseline edit' 'reviewed fixture changed for AggregatorRouter'

# A reviewed tuple-array API becomes protected recursively, including same-typed nested names.
reset_case
nested_function='{type:"function",name:"nestedRoutes",inputs:[{name:"routes",type:"tuple[][2]",components:[{name:"legs",type:"tuple[3][]",components:[{name:"gross",type:"uint256"},{name:"net",type:"uint256"}]}]}],outputs:[{name:"totals",type:"uint256[]"}],stateMutability:"view"}'
nested_signature='nestedRoutes(((uint256,uint256)[3][])[][2])'
add_function AggregatorRouter "$nested_function" "$nested_signature"
fixture="$scratch/test/fixtures/interface-abi/AggregatorRouter.json"
old_hash="$(jq -cS . "$fixture" | cast keccak)"
jq -L "$scratch/tools/abi" --argjson entry "$(jq -cn "$nested_function")" \
  'include "compatibility"; .abi += [$entry] | .abi |= normalize_abi' "$fixture" >"$test_dir/updated.json"
mv "$test_dir/updated.json" "$fixture"
new_hash="$(jq -cS . "$fixture" | cast keccak)"
sed "s/$old_hash/$new_hash/" "$scratch/tools/check-interface-abi.sh" >"$test_dir/updated.sh"
mv "$test_dir/updated.sh" "$scratch/tools/check-interface-abi.sh"
expect_pass 'an explicitly reviewed nested tuple-array API'
mutate AggregatorRouter '.abi |= map(if .name == "nestedRoutes" then .inputs[0].components[0].components |= reverse else . end)'
expect_failure 'same-typed component reordering inside nested tuple arrays' 'AggregatorRouter ABI changed'
mutate AggregatorRouter '.abi |= map(if .name == "nestedRoutes" then .inputs[0].components[0].components |= reverse | .inputs[0].components[0].type = "tuple[4][]" else . end) | del(.methodIdentifiers["nestedRoutes(((uint256,uint256)[3][])[][2])"])'
selector="$(cast sig 'nestedRoutes(((uint256,uint256)[4][])[][2])')"
mutate AggregatorRouter ".methodIdentifiers[\"nestedRoutes(((uint256,uint256)[4][])[][2])\"] = \"${selector#0x}\""
expect_failure 'a changed nested tuple-array dimension' 'AggregatorRouter ABI changed'

printf 'interface-abi test: %s regression cases passed\n' "$passed"
