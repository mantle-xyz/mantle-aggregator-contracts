#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
GITMODULES_FILE="$ROOT_DIR/.gitmodules"
LOCK_FILE="$ROOT_DIR/foundry.lock"
REMAPPINGS_FILE="$ROOT_DIR/remappings.txt"
# The complete dependency set. A library outside this list has no pinned tag or revision below.
DEPENDENCIES="lib/forge-std lib/openzeppelin-contracts lib/openzeppelin-contracts-upgradeable"
# The only remapping allowed to serve each protected import prefix, written as Forge prints it.
LOCKED_REMAPPINGS=(
    'forge-std/=lib/forge-std/src/'
    '@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/'
    '@openzeppelin/contracts-upgradeable/=lib/openzeppelin-contracts-upgradeable/contracts/'
)
export GIT_NO_LAZY_FETCH=1

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || fail "required command is unavailable: $1"
}

# Prints a word list as one sorted space-separated line, so sets compare as plain strings.
sorted_words() {
    tr ' ' '\n' | awk 'NF' | LC_ALL=C sort | paste -sd ' ' -
}

check_dependency_set() {
    local expected gitlinks modules locks

    expected="$(printf '%s' "$DEPENDENCIES" | sorted_words)"
    gitlinks="$(git -C "$ROOT_DIR" ls-files --stage | awk '$1 == "160000" { print $4 }' | sorted_words)" ||
        fail "could not read the gitlinks"
    [[ "$gitlinks" == "$expected" ]] ||
        fail "gitlinks are [${gitlinks}], expected exactly [$expected]"
    modules="$(git config -f "$GITMODULES_FILE" --get-regexp '^submodule\..*\.path$' 2>/dev/null |
        awk '{ print $2 }' | sorted_words || true)"
    [[ "$modules" == "$expected" ]] ||
        fail ".gitmodules paths are [${modules}], expected exactly [$expected]"
    locks="$(jq -r 'keys[]' "$LOCK_FILE" | sorted_words)" || fail "could not read foundry.lock"
    [[ "$locks" == "$expected" ]] ||
        fail "foundry.lock entries are [${locks}], expected exactly [$expected]"
}

check_dependency_clean() {
    local path="$1"
    local dirty

    dirty="$(git -C "$ROOT_DIR/$path" status \
        --porcelain --untracked-files=all --ignore-submodules=all)" ||
        fail "could not read $path worktree status"
    [[ -z "$dirty" ]] || fail "$path worktree is dirty: $dirty"
}

check_submodule_config() {
    local name="$1"
    local expected_path="$2"
    local expected_url="$3"
    local actual_path actual_url

    actual_path="$(git config -f "$GITMODULES_FILE" --get-all "submodule.$name.path" 2>/dev/null || true)"
    [[ "$actual_path" == "$expected_path" ]] ||
        fail "$name .gitmodules path is ${actual_path:-missing}, expected $expected_path"
    actual_url="$(git config -f "$GITMODULES_FILE" --get-all "submodule.$name.url" 2>/dev/null || true)"
    [[ "$actual_url" == "$expected_url" ]] ||
        fail "$name .gitmodules URL is ${actual_url:-missing}, expected $expected_url"
}

check_tagged_dependency() {
    local path="$1"
    local tag="$2"
    local revision="$3"
    local tag_revision gitlink head

    [[ -d "$ROOT_DIR/$path" ]] || fail "dependency directory is missing: $path"
    check_dependency_clean "$path"
    git -C "$ROOT_DIR/$path" cat-file -e "$revision^{commit}" 2>/dev/null ||
        fail "$path is missing commit $revision"
    git -C "$ROOT_DIR/$path" show-ref --verify --quiet "refs/tags/$tag" ||
        fail "$path is missing tag $tag"
    tag_revision="$(git -C "$ROOT_DIR/$path" rev-parse "refs/tags/$tag^{}")"
    [[ "$tag_revision" == "$revision" ]] ||
        fail "$path tag $tag points to $tag_revision, expected $revision"

    gitlink="$(git -C "$ROOT_DIR" ls-files --stage -- "$path" | awk '$1 == "160000" { print $2 }')"
    [[ "$gitlink" == "$revision" ]] ||
        fail "$path gitlink is ${gitlink:-missing}, expected $revision"
    head="$(git -C "$ROOT_DIR/$path" rev-parse HEAD)"
    [[ "$head" == "$revision" ]] ||
        fail "$path HEAD is $head, expected $revision"

    jq -e --arg path "$path" --arg tag "$tag" --arg revision "$revision" '
        .[$path] == {"tag": {"name": $tag, "rev": $revision}}
    ' "$LOCK_FILE" >/dev/null ||
        fail "$path foundry.lock entry must contain only tag.name=$tag and tag.rev=$revision"
}

check_remapping() {
    local expected="$1"
    local prefix="${expected%%=*}"
    local actual

    # A context-qualified entry (`context:prefix=target`) still rebinds the prefix for that context,
    # so it counts as a second, conflicting remapping.
    actual="$(awk -v prefix="$prefix" '
        {
            lhs = $0
            sub(/=.*/, "", lhs)
            sub(/^.*:/, "", lhs)
            if (lhs == prefix) print
        }
    ' "$REMAPPINGS_FILE")"
    [[ "$actual" == "$expected" ]] ||
        fail "$prefix remapping must appear exactly once in remappings.txt as: $expected"
}

is_locked_remapping() {
    local locked

    for locked in "${LOCKED_REMAPPINGS[@]}"; do
        [[ "$1" != "$locked" ]] || return 0
    done
    return 1
}

# Prints the locked remapping whose protected prefix overlaps the given prefix: the same prefix, a
# sub-path such as @openzeppelin/contracts/governance/, or a parent or partial prefix such as
# @openzeppelin/. Either string being a prefix of the other counts.
overlapped_locked_remapping() {
    local prefix="$1"
    local locked protected

    for locked in "${LOCKED_REMAPPINGS[@]}"; do
        protected="${locked%%=*}"
        if [[ "$prefix" == "$protected"* || "$protected" == "$prefix"* ]]; then
            printf '%s\n' "$locked"
            return 0
        fi
    done
    return 1
}

# remappings.txt is only one input. Forge merges it with FOUNDRY_REMAPPINGS or DAPP_REMAPPINGS,
# foundry.toml (including profile sections and ~/.foundry/foundry.toml), and the remappings it
# auto-detects in the library directories, and forge remappings prints the merged list. A build
# without remapping flags hands the compiler a subset of these entries (it drops, for example, a
# later entry nested under an earlier one) plus absolute-path copies of context-qualified entries,
# so checking this list covers the build. Forge runs from the project root, so the project .env
# and inherited FOUNDRY_* and DAPP_* variables apply exactly as in a build from the same shell;
# --profile pins only the profile, even when FOUNDRY_PROFILE is set in another letter case.
check_effective_remappings() {
    local profile="$1"
    local remappings remapping prefix locked count

    remappings="$(cd "$ROOT_DIR" && forge remappings --root "$ROOT_DIR" --profile "$profile")" ||
        fail "forge remappings failed for the $profile profile"
    while IFS= read -r remapping; do
        [[ -n "$remapping" ]] || continue
        [[ "$remapping" == *=* ]] ||
            fail "forge remappings printed an unexpected $profile profile line: $remapping"
        if is_locked_remapping "$remapping"; then
            continue
        fi
        # Split like solc: the target follows the first '=', and a context ends at the first ':'.
        # A context-qualified entry counts even when its target is the locked one.
        prefix="${remapping%%=*}"
        prefix="${prefix#*:}"
        if locked="$(overlapped_locked_remapping "$prefix")"; then
            fail "Forge applies $remapping in the $profile profile; it overlaps the protected" \
                "prefix ${locked%%=*}, which only the global remapping $locked may serve"
        fi
    done <<<"$remappings"
    for locked in "${LOCKED_REMAPPINGS[@]}"; do
        count="$(grep -Fxc -- "$locked" <<<"$remappings" || true)"
        [[ "$count" == 1 ]] ||
            fail "Forge must apply $locked exactly once in the $profile profile, found $count"
    done
}

require_command git
require_command jq
require_command forge

check_dependency_set

check_submodule_config \
    "lib/forge-std" \
    "lib/forge-std" \
    "https://github.com/foundry-rs/forge-std.git"
check_submodule_config \
    "lib/openzeppelin-contracts" \
    "lib/openzeppelin-contracts" \
    "https://github.com/OpenZeppelin/openzeppelin-contracts.git"
check_submodule_config \
    "lib/openzeppelin-contracts-upgradeable" \
    "lib/openzeppelin-contracts-upgradeable" \
    "https://github.com/OpenZeppelin/openzeppelin-contracts-upgradeable.git"

check_tagged_dependency \
    "lib/forge-std" \
    "v1.9.7" \
    "77041d2ce690e692d6e03cc812b57d1ddaa4d505"
check_tagged_dependency \
    "lib/openzeppelin-contracts" \
    "v5.6.1" \
    "5fd1781b1454fd1ef8e722282f86f9293cacf256"
check_tagged_dependency \
    "lib/openzeppelin-contracts-upgradeable" \
    "v5.6.1" \
    "7bf4727aacdbfaa0f36cbd664654d0c9e1dc52bf"

# Each import prefix must resolve to exactly one locked library. In particular, the nested
# OpenZeppelin copy under lib/openzeppelin-contracts-upgradeable/lib must never serve
# @openzeppelin/contracts/. remappings.txt must declare every locked remapping itself, and the
# remappings Forge applies in the test (default) and release (production) profiles may add nothing
# else that overlaps a protected prefix.
for locked in "${LOCKED_REMAPPINGS[@]}"; do
    check_remapping "$locked"
done
for profile in default production; do
    check_effective_remappings "$profile"
done

printf 'Dependency locks match submodule config, clean worktrees, tags, revisions, gitlinks, HEADs, and effective remappings.\n'
