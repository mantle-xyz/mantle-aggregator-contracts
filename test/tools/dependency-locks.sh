#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
FIXTURE_ROOT="$TEST_DIR/repo"
FIXTURE_GATE="$FIXTURE_ROOT/tools/check-dependency-locks.sh"
GATE_OUTPUT="$TEST_DIR/gate-output"
FAILURES=0

FORGE_STD_REV="77041d2ce690e692d6e03cc812b57d1ddaa4d505"
OZ_REV="5fd1781b1454fd1ef8e722282f86f9293cacf256"
OZ_PREVIOUS_REV="c64a1edb67b6e3f4a15cca8909c9482ad33a02b0"
OZ_UPGRADEABLE_REV="7bf4727aacdbfaa0f36cbd664654d0c9e1dc52bf"
FORGE_STD_REMAPPING="forge-std/=lib/forge-std/src/"
OZ_REMAPPING="@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/"
NESTED_OZ_REMAPPING="@openzeppelin/contracts/=lib/openzeppelin-contracts-upgradeable/lib/openzeppelin-contracts/contracts/"
UPGRADEABLE_REMAPPING="@openzeppelin/contracts-upgradeable/=lib/openzeppelin-contracts-upgradeable/contracts/"
UNPINNED_PATH="lib/unpinned-library"

trap 'rm -rf "$TEST_DIR"' EXIT

add_fixture_dependency() {
    local path="$1"
    local revision="$2"

    mkdir -p "$(dirname "$FIXTURE_ROOT/$path")"
    # The source is a detached submodule checkout; naming the unborn default branch keeps clone from
    # printing initial-branch advice. The fixture is detached immediately below either way.
    git -c init.defaultBranch=main clone --quiet --shared --no-checkout \
        "$ROOT_DIR/$path" "$FIXTURE_ROOT/$path"
    git -C "$FIXTURE_ROOT/$path" switch --quiet --detach "$revision"
    git -C "$FIXTURE_ROOT" update-index --add --cacheinfo "160000,$revision,$path"
}

run_gate() {
    bash "$FIXTURE_GATE"
}

expect_gate_failure() {
    local scenario="$1"
    local expected_message="$2"

    if run_gate >"$GATE_OUTPUT" 2>&1; then
        printf 'FAIL: dependency gate accepted %s\n' "$scenario" >&2
        FAILURES=$((FAILURES + 1))
    elif ! grep -F -- "$expected_message" "$GATE_OUTPUT" >/dev/null; then
        printf 'FAIL: dependency gate rejected %s for an unexpected reason:\n' "$scenario" >&2
        sed 's/^/  /' "$GATE_OUTPUT" >&2
        FAILURES=$((FAILURES + 1))
    fi
}

mkdir -p "$FIXTURE_ROOT/tools"
git init --quiet "$FIXTURE_ROOT"
cp "$ROOT_DIR/.gitmodules" "$FIXTURE_ROOT/.gitmodules"
cp "$ROOT_DIR/foundry.lock" "$FIXTURE_ROOT/foundry.lock"
cp "$ROOT_DIR/remappings.txt" "$FIXTURE_ROOT/remappings.txt"
cp "$ROOT_DIR/tools/check-dependency-locks.sh" "$FIXTURE_GATE"

add_fixture_dependency "lib/forge-std" "$FORGE_STD_REV"
add_fixture_dependency "lib/openzeppelin-contracts" "$OZ_REV"
add_fixture_dependency "lib/openzeppelin-contracts-upgradeable" "$OZ_UPGRADEABLE_REV"

run_gate

grep -Fvx -- "$UPGRADEABLE_REMAPPING" "$ROOT_DIR/remappings.txt" \
    >"$FIXTURE_ROOT/remappings.txt"
if DEPENDENCY_LOCK_ROOT="$ROOT_DIR" bash "$FIXTURE_GATE" >"$GATE_OUTPUT" 2>&1; then
    printf 'FAIL: dependency gate accepted a production root override\n' >&2
    FAILURES=$((FAILURES + 1))
elif ! grep -F -- "remapping must appear exactly once" "$GATE_OUTPUT" >/dev/null; then
    printf 'FAIL: dependency gate ignored the fixture for an unexpected reason:\n' >&2
    sed 's/^/  /' "$GATE_OUTPUT" >&2
    FAILURES=$((FAILURES + 1))
fi
cp "$ROOT_DIR/remappings.txt" "$FIXTURE_ROOT/remappings.txt"

# A library added next to the pinned three must not slip past the gate unpinned, whichever of the
# gitlinks, .gitmodules, or foundry.lock it first appears in.
git -C "$FIXTURE_ROOT" update-index --add --cacheinfo "160000,$FORGE_STD_REV,$UNPINNED_PATH"
expect_gate_failure "an unpinned extra gitlink" "gitlinks are ["
git -C "$FIXTURE_ROOT" update-index --force-remove "$UNPINNED_PATH"

git config -f "$FIXTURE_ROOT/.gitmodules" "submodule.$UNPINNED_PATH.path" "$UNPINNED_PATH"
expect_gate_failure "an unpinned extra .gitmodules entry" ".gitmodules paths are ["
cp "$ROOT_DIR/.gitmodules" "$FIXTURE_ROOT/.gitmodules"

jq --arg path "$UNPINNED_PATH" --arg revision "$FORGE_STD_REV" \
    '.[$path] = {"rev": $revision}' \
    "$ROOT_DIR/foundry.lock" >"$FIXTURE_ROOT/foundry.lock"
expect_gate_failure "an unpinned extra foundry.lock entry" "foundry.lock entries are ["
cp "$ROOT_DIR/foundry.lock" "$FIXTURE_ROOT/foundry.lock"

git config -f "$FIXTURE_ROOT/.gitmodules" --unset \
    'submodule.lib/openzeppelin-contracts-upgradeable.url'
expect_gate_failure "a missing upgradeable submodule URL" ".gitmodules URL is missing"
cp "$ROOT_DIR/.gitmodules" "$FIXTURE_ROOT/.gitmodules"

git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts" tag --delete v5.6.1 >/dev/null
expect_gate_failure "a missing OpenZeppelin tag" "is missing tag v5.6.1"
# Recreate a lightweight fixture tag without inheriting an operator's signed-tag/editor settings.
# This affects only the temporary clone, never repository commit or tag signing policy.
git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts" -c tag.gpgSign=false tag v5.6.1 "$OZ_REV"

jq --arg revision "$OZ_PREVIOUS_REV" \
    '."lib/openzeppelin-contracts".tag.rev = $revision' \
    "$ROOT_DIR/foundry.lock" >"$FIXTURE_ROOT/foundry.lock"
expect_gate_failure "a wrong OpenZeppelin lock revision" "foundry.lock entry must contain only"
cp "$ROOT_DIR/foundry.lock" "$FIXTURE_ROOT/foundry.lock"

git -C "$FIXTURE_ROOT" update-index \
    --cacheinfo "160000,$OZ_PREVIOUS_REV,lib/openzeppelin-contracts"
expect_gate_failure "a wrong OpenZeppelin gitlink" "gitlink is $OZ_PREVIOUS_REV"
git -C "$FIXTURE_ROOT" update-index \
    --cacheinfo "160000,$OZ_REV,lib/openzeppelin-contracts"

git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts" switch --quiet --detach "$OZ_PREVIOUS_REV"
expect_gate_failure "a wrong OpenZeppelin HEAD" "HEAD is $OZ_PREVIOUS_REV"
git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts" switch --quiet --detach "$OZ_REV"

grep -Fvx -- "$UPGRADEABLE_REMAPPING" "$ROOT_DIR/remappings.txt" \
    >"$FIXTURE_ROOT/remappings.txt"
expect_gate_failure "a missing upgradeable remapping" "remapping must appear exactly once"
cp "$ROOT_DIR/remappings.txt" "$FIXTURE_ROOT/remappings.txt"

printf '%s\n' 'src/:@openzeppelin/contracts-upgradeable/=lib/wrong/contracts/' \
    >>"$FIXTURE_ROOT/remappings.txt"
expect_gate_failure "a context-qualified upgradeable remapping conflict" \
    "remapping must appear exactly once"
cp "$ROOT_DIR/remappings.txt" "$FIXTURE_ROOT/remappings.txt"

grep -Fvx -- "$OZ_REMAPPING" "$ROOT_DIR/remappings.txt" >"$FIXTURE_ROOT/remappings.txt"
printf '%s\n' "$NESTED_OZ_REMAPPING" >>"$FIXTURE_ROOT/remappings.txt"
expect_gate_failure "OpenZeppelin served from the nested upgradeable copy" \
    "@openzeppelin/contracts/ remapping must appear exactly once"
cp "$ROOT_DIR/remappings.txt" "$FIXTURE_ROOT/remappings.txt"

printf '%s\n' "$FORGE_STD_REMAPPING" >>"$FIXTURE_ROOT/remappings.txt"
expect_gate_failure "a duplicated forge-std remapping" \
    "forge-std/ remapping must appear exactly once"
cp "$ROOT_DIR/remappings.txt" "$FIXTURE_ROOT/remappings.txt"

touch "$FIXTURE_ROOT/lib/forge-std/dependency-lock-untracked"
expect_gate_failure "an untracked forge-std file" "lib/forge-std worktree is dirty"
rm -f "$FIXTURE_ROOT/lib/forge-std/dependency-lock-untracked"

printf '\n' >>"$FIXTURE_ROOT/lib/openzeppelin-contracts/README.md"
expect_gate_failure "an unstaged openzeppelin-contracts change" \
    "lib/openzeppelin-contracts worktree is dirty"
git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts" restore --worktree README.md

printf '\n' >>"$FIXTURE_ROOT/lib/openzeppelin-contracts-upgradeable/README.md"
git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts-upgradeable" add README.md
expect_gate_failure "a staged openzeppelin-contracts-upgradeable change" \
    "lib/openzeppelin-contracts-upgradeable worktree is dirty"
git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts-upgradeable" restore --staged --worktree README.md

if ((FAILURES != 0)); then
    exit 1
fi

run_gate
