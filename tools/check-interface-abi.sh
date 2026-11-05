#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT_DIR"

fail() { echo "interface-abi gate: $*" >&2; exit 1; }
for tool in forge jq cast; do
  command -v "$tool" >/dev/null || fail "$tool is required"
done
case "${INTERFACE_ABI_SKIP_BUILD:-0}" in
  0) FOUNDRY_PROFILE=production forge build --offline --force --skip test --skip script --ast --out out-production ;;
  1) ;;
  *) fail 'INTERFACE_ABI_SKIP_BUILD must be 0 or 1' ;;
esac

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

check_abi() {
  local contract="$1" source="$2" expected_hash="$3"
  local fixture="test/fixtures/interface-abi/$contract.json"
  local artifact_dir
  artifact_dir="out-production/$(basename "$source")"
  local artifact="$artifact_dir/$contract.json"
  local normalized="$scratch/$contract.json"
  local observed_hash candidate signature kind digest identifier

  [[ -f "$source" ]] || fail "missing source $source"
  jq -e --arg contract "$contract" --arg source "$source" '
    .contract == $contract and .source == $source and (.abi | type == "array")
  ' "$fixture" >/dev/null || fail "invalid fixture for $contract"
  observed_hash="$(jq -cS . "$fixture" | cast keccak)"
  [[ "$observed_hash" == "$expected_hash" ]] || fail "reviewed fixture changed for $contract"
  jq -L tools/abi -e 'include "compatibility"; .abi | normalize_abi' "$fixture" \
    >"$scratch/$contract.baseline.json" || fail "malformed fixture ABI for $contract"
  jq -e --slurpfile normalized "$scratch/$contract.baseline.json" '.abi == $normalized[0]' \
    "$fixture" >/dev/null || fail "fixture ABI is not normalized for $contract"

  # A profile-suffixed output alongside the canonical artifact can otherwise hide a stale build.
  for candidate in "$artifact_dir/$contract."*.json; do
    [[ ! -e "$candidate" ]] || fail "profile-suffixed artifact for $contract"
  done
  [[ -f "$artifact" ]] || fail "invalid artifact for $contract: missing $artifact"
  jq -se --arg contract "$contract" --arg source "$source" '
    length == 1 and (.[0] |
      (.metadata.settings.compilationTarget == {($source): $contract}) and
      (.methodIdentifiers | type == "object"))
  ' "$artifact" >/dev/null || fail "invalid artifact for $contract"
  jq -L tools/abi -e 'include "compatibility"; .abi | normalize_abi' "$artifact" \
    >"$normalized" || fail "malformed ABI for $contract"
  jq -L tools/abi -e --slurpfile baseline "$scratch/$contract.baseline.json" \
    'include "compatibility"; assert_compatible($baseline[0])' "$normalized" \
    >/dev/null || fail "$contract ABI changed"

  # Immutable Engine has a closed callable surface. In particular, a new initializer,
  # configuration setter, or proxy-upgrade entrypoint must never pass as an additive API.
  if [[ "$contract" == RouterEngine ]]; then
    jq -e --slurpfile baseline "$scratch/$contract.baseline.json" '
      map(select(.type == "function" or .type == "receive" or .type == "fallback")) ==
      ($baseline[0] | map(select(.type == "function" or .type == "receive" or .type == "fallback")))
    ' "$normalized" >/dev/null || fail "RouterEngine immutable callable surface changed"
  fi

  # Derive identifiers from canonical tuple signatures rather than trusting stored selectors.
  jq -L tools/abi -r 'include "compatibility"; .[] |
    select(.type == "function" or .type == "event" or .type == "error") |
    [.type, abi_signature] | @tsv' "$normalized" >"$scratch/signatures.tsv"
  : >"$scratch/identifiers.tsv"
  while IFS=$'\t' read -r kind signature; do
    digest="$(cast keccak "$signature")"
    if [[ "$kind" == event ]]; then identifier="$digest"; else identifier="${digest:0:10}"; fi
    printf '%s\t%s\t%s\n' "$kind" "$signature" "$identifier" >>"$scratch/identifiers.tsv"
  done <"$scratch/signatures.tsv"
  jq -Rn '[inputs | split("\t") | {kind: .[0], signature: .[1], identifier: .[2]}]' \
    <"$scratch/identifiers.tsv" >"$scratch/identifiers.json"
  jq -e '
    [group_by([.kind, .identifier])[] | select(length > 1) |
      error("Identifier collision: \(map(.signature) | join(", "))")] | length == 0
  ' "$scratch/identifiers.json" >/dev/null || fail "identifier collision for $contract"
  jq -e --slurpfile identifiers "$scratch/identifiers.json" '
    .methodIdentifiers == ($identifiers[0] |
      map(select(.kind == "function") | {key: .signature, value: (.identifier | ltrimstr("0x"))}) |
      from_entries)
  ' "$artifact" >/dev/null || fail "method identifiers mismatch for $contract"

  local protected current
  protected="$(jq length "$scratch/$contract.baseline.json")"
  current="$(jq length "$normalized")"
  echo "interface-abi gate: $contract OK ($protected protected entries, $((current - protected)) additions)"
}

# These hashes pin the reviewed ABI fixtures, not selectors alone. Updating a fixture requires
# explicitly reviewing its hash here as well; the normal gate never refreshes a baseline.
check_abi AggregatorRouter src/router/AggregatorRouter.sol "0x335a79abe2e3c2f19eea6c6b52efdd645f52ad1239762e6b7da170bbf18d7246"
check_abi RouterEngine src/engine/RouterEngine.sol "0x85849a8fc8542e2376f2c3503cbaf4d6792045ca02ac2e6eb97d19a1cabe10ee"
check_abi IAggregatorRouter src/interfaces/IAggregatorRouter.sol "0xf8ee0df669c769bd0a4b9f04fd48fe604472f02ac0270ef97dfc4212c69ab67d"
check_abi IRouterEngine src/interfaces/IRouterEngine.sol "0xece4864d54159395a865f1e78ae7c4bfab7a045fe49b2e49da60952ef2e229b1"

check_implementation() {
  local interface="$1" implementation="$2"
  jq -L tools/abi -e --slurpfile interface "$scratch/$interface.json" \
    'include "compatibility"; assert_implements($interface[0])' "$scratch/$implementation.json" \
    >/dev/null || fail "$interface is not implemented by $implementation"
  echo "interface-abi gate: $implementation implements $interface"
}
check_implementation IAggregatorRouter AggregatorRouter
check_implementation IRouterEngine RouterEngine
