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
NESTED_OZ_PATH="lib/openzeppelin-contracts-upgradeable/lib/openzeppelin-contracts"
# OpenZeppelin's .gitignore covers node_modules, so the clean-worktree check cannot see this tree.
IGNORED_SCOPE_DIR="lib/openzeppelin-contracts/node_modules/@openzeppelin/contracts/governance"
# Each of these passes the remappings.txt check. With Forge 1.8.5, each made a probe in src/ compile
# shadow/TimelockController.sol instead of the locked OpenZeppelin file in at least one position in
# remappings.txt.
SUBPATH_REMAPPING="@openzeppelin/contracts/governance/=shadow/"
CONTEXT_REMAPPING="src/:@openzeppelin/contracts/governance/=shadow/"
PARENT_REMAPPING="@openzeppelin/=shadow/"

trap 'rm -rf "$TEST_DIR"' EXIT

# The gate honours inherited Forge settings by design. Clear them so that every case below sees
# only the variables it sets itself.
while IFS= read -r name; do
    case "$name" in
        [Ff][Oo][Uu][Nn][Dd][Rr][Yy]_*|[Dd][Aa][Pp][Pp]_*) unset "$name" ;;
    esac
done <<<"$(compgen -e)"

clone_dependency() {
    local source="$1"
    local destination="$2"
    local revision="$3"

    # The source is a detached submodule checkout; naming the unborn default branch keeps clone from
    # printing initial-branch advice. The clone is detached immediately below either way.
    git -c init.defaultBranch=main clone --quiet --shared --no-checkout "$source" "$destination"
    git -C "$destination" switch --quiet --detach "$revision"
}

add_fixture_dependency() {
    local path="$1"
    local revision="$2"

    mkdir -p "$(dirname "$FIXTURE_ROOT/$path")"
    clone_dependency "$ROOT_DIR/$path" "$FIXTURE_ROOT/$path" "$revision"
    git -C "$FIXTURE_ROOT" update-index --add --cacheinfo "160000,$revision,$path"
}

run_gate() {
    bash "$FIXTURE_GATE"
}

# Any arguments after the expected message are NAME=value assignments for the gate's environment.
expect_gate_failure() {
    local scenario="$1"
    local expected_message="$2"
    shift 2

    if env "$@" bash "$FIXTURE_GATE" >"$GATE_OUTPUT" 2>&1; then
        printf 'FAIL: dependency gate accepted %s\n' "$scenario" >&2
        FAILURES=$((FAILURES + 1))
    elif ! grep -F -- "$expected_message" "$GATE_OUTPUT" >/dev/null; then
        printf 'FAIL: dependency gate rejected %s for an unexpected reason:\n' "$scenario" >&2
        sed 's/^/  /' "$GATE_OUTPUT" >&2
        FAILURES=$((FAILURES + 1))
    fi
}

expect_gate_success() {
    local scenario="$1"

    if ! run_gate >"$GATE_OUTPUT" 2>&1; then
        printf 'FAIL: dependency gate rejected %s:\n' "$scenario" >&2
        sed 's/^/  /' "$GATE_OUTPUT" >&2
        FAILURES=$((FAILURES + 1))
    fi
}

# Requires Forge itself to report a remapping, so that a passing case is not passing vacuously.
expect_forge_remapping() {
    local profile="$1"
    local remapping="$2"

    if ! (cd "$FIXTURE_ROOT" && forge remappings --root "$FIXTURE_ROOT" --profile "$profile") |
        grep -Fx -- "$remapping" >/dev/null; then
        printf 'FAIL: forge remappings for the %s profile does not report %s\n' \
            "$profile" "$remapping" >&2
        FAILURES=$((FAILURES + 1))
    fi
}

restore_fixture_config() {
    cp "$ROOT_DIR/remappings.txt" "$FIXTURE_ROOT/remappings.txt"
    cp "$ROOT_DIR/foundry.toml" "$FIXTURE_ROOT/foundry.toml"
}

prepend_remapping() {
    { printf '%s\n' "$1"; cat "$ROOT_DIR/remappings.txt"; } >"$FIXTURE_ROOT/remappings.txt"
}

append_remapping() {
    { cat "$ROOT_DIR/remappings.txt"; printf '%s\n' "$1"; } >"$FIXTURE_ROOT/remappings.txt"
}

# Sets `remappings` in one foundry.toml profile section, directly below its header.
set_toml_remapping() {
    local section="$1"
    local remapping="$2"
    local line="remappings = [\"$remapping\"]"

    awk -v header="[$section]" -v line="$line" '{ print } $0 == header { print line }' \
        "$ROOT_DIR/foundry.toml" >"$FIXTURE_ROOT/foundry.toml"
    grep -Fx -- "$line" "$FIXTURE_ROOT/foundry.toml" >/dev/null || {
        printf 'FAIL: foundry.toml has no [%s] section\n' "$section" >&2
        exit 1
    }
}

mkdir -p "$FIXTURE_ROOT/tools"
git init --quiet "$FIXTURE_ROOT"
cp "$ROOT_DIR/.gitmodules" "$FIXTURE_ROOT/.gitmodules"
cp "$ROOT_DIR/foundry.lock" "$FIXTURE_ROOT/foundry.lock"
cp "$ROOT_DIR/tools/check-dependency-locks.sh" "$FIXTURE_GATE"
restore_fixture_config

add_fixture_dependency "lib/forge-std" "$FORGE_STD_REV"
add_fixture_dependency "lib/openzeppelin-contracts" "$OZ_REV"
add_fixture_dependency "lib/openzeppelin-contracts-upgradeable" "$OZ_UPGRADEABLE_REV"

# Forge also auto-detects two package aliases from the library directory names. They overlap no
# protected prefix, so the unmodified fixture must pass with them in place.
for profile in default production; do
    expect_forge_remapping "$profile" "openzeppelin-contracts/=lib/openzeppelin-contracts/"
    expect_forge_remapping "$profile" \
        "openzeppelin-contracts-upgradeable/=lib/openzeppelin-contracts-upgradeable/"
done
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

# The next cases keep each locked line in remappings.txt exactly once, so only the check of the
# remappings Forge applies can reject them. Forge's line order follows the file, and a build drops
# a later remapping nested under an earlier one: the sub-path changed the compiled file only when
# it came first, so both orders are covered.
append_remapping "$SUBPATH_REMAPPING"
expect_gate_failure "an appended OpenZeppelin sub-path remapping" \
    "Forge applies $SUBPATH_REMAPPING in the default profile"
prepend_remapping "$SUBPATH_REMAPPING"
expect_gate_failure "a prepended OpenZeppelin sub-path remapping" \
    "Forge applies $SUBPATH_REMAPPING in the default profile"
append_remapping "$CONTEXT_REMAPPING"
expect_gate_failure "a context-qualified OpenZeppelin sub-path remapping" \
    "Forge applies $CONTEXT_REMAPPING in the default profile"
prepend_remapping "$PARENT_REMAPPING"
expect_gate_failure "a parent OpenZeppelin remapping" \
    "Forge applies $PARENT_REMAPPING in the default profile"
# Forge applies a prefix without its trailing slash as if the slash were present.
prepend_remapping "@openzeppelin/contracts=shadow/"
expect_gate_failure "an OpenZeppelin remapping without a trailing slash" \
    "Forge applies @openzeppelin/contracts/=shadow/ in the default profile"
restore_fixture_config

# The production profile inherits default-profile remappings; its own section changes only the
# release build.
set_toml_remapping "profile.default" "$CONTEXT_REMAPPING"
expect_gate_failure "a default-profile foundry.toml remapping" \
    "Forge applies $CONTEXT_REMAPPING in the default profile"
set_toml_remapping "profile.production" "$CONTEXT_REMAPPING"
expect_gate_failure "a production-profile foundry.toml remapping" \
    "Forge applies $CONTEXT_REMAPPING in the production profile"
# A context-qualified entry counts even when its target is the locked one.
set_toml_remapping "profile.default" "src/:$FORGE_STD_REMAPPING"
expect_gate_failure "a context-qualified copy of the locked forge-std remapping" \
    "Forge applies src/:$FORGE_STD_REMAPPING in the default profile"
restore_fixture_config

mkdir -p "$TEST_DIR/home/.foundry"
printf '[profile.default]\nremappings = ["%s"]\n' "$CONTEXT_REMAPPING" \
    >"$TEST_DIR/home/.foundry/foundry.toml"
expect_gate_failure "a remapping in the user's global foundry.toml" \
    "Forge applies $CONTEXT_REMAPPING in the default profile" HOME="$TEST_DIR/home"

# Forge lists environment remappings first, so a build keeps an environment sub-path, and an
# environment entry for a locked prefix replaces the locked remapping. Forge reads DAPP_REMAPPINGS in
# preference to FOUNDRY_REMAPPINGS.
expect_gate_failure "a FOUNDRY_REMAPPINGS sub-path remapping" \
    "Forge applies $SUBPATH_REMAPPING in the default profile" \
    FOUNDRY_REMAPPINGS="$SUBPATH_REMAPPING"
expect_gate_failure "a DAPP_REMAPPINGS override of the locked prefix" \
    "Forge applies @openzeppelin/contracts/=shadow/contracts/ in the default profile" \
    DAPP_REMAPPINGS="@openzeppelin/contracts/=shadow/contracts/"
# Forge loads the project .env itself when it runs from the project root, as the gate runs it.
printf 'FOUNDRY_REMAPPINGS=%s\n' "$PARENT_REMAPPING" >"$FIXTURE_ROOT/.env"
expect_gate_failure "a FOUNDRY_REMAPPINGS remapping in the project .env" \
    "Forge applies $PARENT_REMAPPING in the default profile"
rm -f "$FIXTURE_ROOT/.env"

# Forge auto-detects a package scope it finds under lib/, including in ignored directories such as
# the node_modules tree of an npm install inside a pinned dependency.
mkdir -p "$FIXTURE_ROOT/$IGNORED_SCOPE_DIR"
printf 'contract TimelockController {}\n' >"$FIXTURE_ROOT/$IGNORED_SCOPE_DIR/TimelockController.sol"
scope_remapping="@openzeppelin/=lib/openzeppelin-contracts/node_modules/@openzeppelin/contracts/"
expect_gate_failure "an auto-detected parent remapping from an ignored node_modules tree" \
    "Forge applies $scope_remapping in the default profile"
rm -rf "$FIXTURE_ROOT/lib/openzeppelin-contracts/node_modules"

# Forge also reads the remappings of a library directory that has its own foundry.toml. For this
# context-qualified parent prefix it emits @openzeppelin entries scoped to the project's src/, some
# with the locked targets; the gate rejects all of them.
mkdir -p "$FIXTURE_ROOT/lib/vendored"
printf '[profile.default]\n' >"$FIXTURE_ROOT/lib/vendored/foundry.toml"
printf 'src/:@openzeppelin/=src/\n' >"$FIXTURE_ROOT/lib/vendored/remappings.txt"
expect_gate_failure "remappings from a vendored library's own configuration" \
    "Forge applies src/:@openzeppelin/"
rm -rf "$FIXTURE_ROOT/lib/vendored"

# A recursive submodule checkout fills in the OpenZeppelin copy nested in the upgradeable library.
# Forge scopes it to that library under the openzeppelin-contracts/ alias, which overlaps no
# protected prefix, and Forge keeps serving @openzeppelin/contracts/ from the locked library.
nested_revision="$(git -C "$FIXTURE_ROOT/lib/openzeppelin-contracts-upgradeable" \
    rev-parse HEAD:lib/openzeppelin-contracts)"
clone_dependency "$ROOT_DIR/lib/openzeppelin-contracts" "$FIXTURE_ROOT/$NESTED_OZ_PATH" \
    "$nested_revision"
expect_forge_remapping default \
    "lib/openzeppelin-contracts-upgradeable/:openzeppelin-contracts/=$NESTED_OZ_PATH/"
expect_gate_success "the nested OpenZeppelin checkout of a recursive submodule update"
# A foundry.toml entry that serves @openzeppelin/contracts/ from that copy to the upgradeable
# library is invisible to the remappings.txt check.
nested_remapping="lib/openzeppelin-contracts-upgradeable/:@openzeppelin/contracts/=$NESTED_OZ_PATH/contracts/"
set_toml_remapping "profile.default" "$nested_remapping"
expect_gate_failure "OpenZeppelin served from the nested copy through foundry.toml" \
    "Forge applies $nested_remapping in the default profile"
restore_fixture_config
rm -rf "${FIXTURE_ROOT:?}/$NESTED_OZ_PATH"
mkdir "$FIXTURE_ROOT/$NESTED_OZ_PATH"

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
