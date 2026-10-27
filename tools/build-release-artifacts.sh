#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly REPO_ROOT
cd "$REPO_ROOT"

readonly ARTIFACT_ROOT="out-production"

command -v forge >/dev/null || { echo "release-artifact gate: forge is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "release-artifact gate: jq is required" >&2; exit 1; }

# --force clears out-production and cache-production first, so every artifact checked below comes
# from this build and nothing left by an earlier configuration reaches a release. --ast records each
# source unit's AST in its artifacts for the target-list completeness check at the end.
FOUNDRY_PROFILE=production forge build --offline --force --ast

# source:contract of every target checked below, for the completeness check.
CHECKED=()

expect_setting() {
  local artifact="$1"
  local contract="$2"
  local label="$3"
  local path="$4"
  local expected="$5"
  local actual

  actual="$(jq -cS "$path" "$artifact")" || {
    echo "release-artifact gate: unreadable production artifact $artifact" >&2
    exit 1
  }
  [[ "$actual" == "$expected" ]] || {
    echo "release-artifact gate: $contract $label is $actual, expected $expected" >&2
    exit 1
  }
}

check_release_artifact() {
  local source="$1"
  local contract="$2"
  local artifact="$ARTIFACT_ROOT/${source##*/}/$contract.json"
  local sibling

  [[ -s "$artifact" ]] || {
    echo "release-artifact gate: missing production artifact $artifact" >&2
    exit 1
  }
  # Once a source compiles under a second compiler profile, Foundry writes Contract.<profile>.json
  # next to Contract.json, and a consumer of the plain name can silently read the wrong pipeline.
  for sibling in "${artifact%.json}".*.json; do
    [[ -e "$sibling" ]] || continue
    echo "release-artifact gate: $contract has a profile-suffixed artifact $sibling" >&2
    exit 1
  done

  # The reviewed production pipeline from foundry.toml, as recorded by solc in the artifact itself.
  expect_setting "$artifact" "$contract" "compilation target" \
    '.metadata.settings.compilationTarget' "{\"$source\":\"$contract\"}"
  expect_setting "$artifact" "$contract" "compiler" '.metadata.compiler.version' '"0.8.28+commit.7893614a"'
  expect_setting "$artifact" "$contract" "optimizer" '.metadata.settings.optimizer' '{"enabled":true,"runs":200}'
  expect_setting "$artifact" "$contract" "via-IR" '.metadata.settings.viaIR // false' 'true'
  expect_setting "$artifact" "$contract" "EVM version" '.metadata.settings.evmVersion' '"prague"'
  expect_setting "$artifact" "$contract" "bytecode metadata" \
    '.metadata.settings.metadata' '{"appendCBOR":false,"bytecodeHash":"none"}'

  CHECKED+=("$source:$contract")
  echo "release-artifact gate: $contract OK ($artifact)"
}

# The checked targets must be exactly the concrete contracts the compiler sees under src/: kind
# "contract" and not abstract. Reading the AST rather than matching source text means that comments,
# line breaks or spacing inside a declaration cannot hide a deployable contract. Interfaces,
# libraries and abstract contracts deploy nothing on their own and are excluded.
check_target_list_complete() {
  local found missing_ast concrete checked
  # shellcheck disable=SC2016 # $source and $ast are jq variables, not shell expansions.
  found="$(find "$ARTIFACT_ROOT" -name '*.json' -not -path "$ARTIFACT_ROOT/build-info/*" -print0 \
    | xargs -0 jq -r '
      ((.metadata.settings.compilationTarget // {}) | keys | first // "") as $source
      | select($source | startswith("src/"))
      | if (.ast | type) != "object" then "missing-ast \($source)"
        else .ast as $ast
          | $ast.nodes[]
          | select(.nodeType == "ContractDefinition" and .contractKind == "contract" and (.abstract | not))
          | "\($ast.absolutePath):\(.name)"
        end
    ')" || {
    echo "release-artifact gate: unreadable production artifacts in $ARTIFACT_ROOT" >&2
    exit 1
  }
  missing_ast="$(grep '^missing-ast ' <<<"$found" | sort -u || true)"
  [[ -z "$missing_ast" ]] || {
    echo "release-artifact gate: production artifact without an AST: ${missing_ast//missing-ast /}" >&2
    exit 1
  }
  concrete="$(sort -u <<<"$found")"
  checked="$(printf '%s\n' "${CHECKED[@]}" | sort -u)"
  [[ "$concrete" == "$checked" ]] || {
    echo "release-artifact gate: checked targets differ from the concrete contracts under src/" >&2
    diff <(printf '%s\n' "$checked") <(printf '%s\n' "$concrete") \
      | sed -n -e 's/^> /  not checked: /p' -e 's/^< /  not a concrete contract under src\/: /p' >&2 || true
    exit 1
  }
  echo "release-artifact gate: target list covers every concrete contract under src/"
}

# Exact production source/contract pairs, as in tools/check-contract-sizes.sh. Add every new
# production contract to both; check_target_list_complete rejects any that is missing.
check_release_artifact src/MantleAggregator.sol MantleAggregator

check_release_artifact src/router/AggregatorRouter.sol AggregatorRouter
check_release_artifact src/engine/RouterEngine.sol RouterEngine

check_release_artifact src/adapter/AdapterRegistry.sol AdapterRegistry
check_release_artifact src/adapter/MoeClassicAdapter.sol MoeClassicExecutor
check_release_artifact src/adapter/MoeClassicAdapter.sol MoeClassicQuoter
check_release_artifact src/adapter/MoeLBAdapter.sol MoeLBExecutor
check_release_artifact src/adapter/MoeLBAdapter.sol MoeLBQuoter
check_release_artifact src/adapter/V3Adapter.sol V3Executor
check_release_artifact src/adapter/V3Adapter.sol V3Quoter
check_release_artifact src/adapter/MantlePropAmmAdapter.sol MantlePropAmmExecutor
check_release_artifact src/adapter/MantlePropAmmAdapter.sol MantlePropAmmQuoter

check_target_list_complete

echo "Release compiler artifact pipelines verified"
