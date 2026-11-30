#!/bin/bash
# The local and hosted entry point for the phone lane's arm64 Mini Simulator app.
set -euo pipefail

fail() { printf 'Phone Mini: %s\n' "$*" >&2; exit 1; }
[[ $# == 1 ]] || fail "usage: $0 NEW_OUTPUT_DIRECTORY"
[[ ! -e $1 && ! -L $1 ]] || fail "output already exists: $1"
root=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
lock="$root/xcfs/phone-lane.lock.json"
# Read the lock from the revision being built, not from an uncommitted edit.
git -C "$root" show HEAD:xcfs/phone-lane.lock.json | cmp -s - "$lock" || fail "commit the input lock before building"

pin() {
    jq -er --arg name "$1" '.[$name].revision | select(test("^[0-9a-f]{40}$"))' "$lock"
}
repo() {
    jq -er --arg name "$1" '.[$name].repository | select(startswith("https://github.com/demrom/"))' "$lock"
}

base=$(pin a-shell)
head=$(git -C "$root" rev-parse HEAD)
git -C "$root" merge-base --is-ancestor "$base" "$head" || fail "HEAD must descend from locked a-shell base $base (use a full clone)"
swiftterm=$(pin SwiftTerm)
[[ $(git -C "$root" rev-parse HEAD:SwiftTerm) == "$swiftterm" ]] || fail "SwiftTerm gitlink does not match the lock"
[[ $(git -C "$root" config --blob HEAD:.gitmodules submodule.SwiftTerm.url) == "$(repo SwiftTerm)" ]] || fail "SwiftTerm repository does not match the lock"

if [[ ${GITHUB_ACTIONS:-} != true ]]; then
    cache="$HOME/Library/Caches/a-shell-build"
    mkdir -p "$cache"
    exec 9>>"$cache/.lock"
    flock -w 900 9 || fail 'timed out waiting for the shared a-Shell build lock'
    free_kib=$(df -Pk /System/Volumes/Data | awk 'NR == 2 { print $4 }')
    (( free_kib >= 30 * 1024 * 1024 )) || fail "local build requires at least 30 GiB free (available: $free_kib KiB)"
fi

mkdir -- "$1"
output=$(cd -- "$1" && pwd -P)
mkdir "$output/inputs" "$output/tmp"
export RUNNER_TEMP="$output/tmp"
export GITHUB_STEP_SUMMARY=${GITHUB_STEP_SUMMARY:-"$output/summary.md"}
inputs="$output/inputs"

fetch() {
    local dir=$1 url=$2 revision=$3
    shift 3
    git init --quiet "$dir"
    git -C "$dir" remote add origin "$url"
    git -C "$dir" fetch --quiet --depth=1 "$@" origin "$revision"
    [[ $(git -C "$dir" rev-parse FETCH_HEAD) == "$revision" ]] || fail "revision mismatch for $url"
}

# Reuse the qualified staging/build recipe without copying and maintaining its
# framework catalog here. Only materialize the two directories it reads.
recipe="$inputs/recipe"
fetch "$recipe" "$(repo a-shell)" "$(pin recipe)" --filter=blob:none
git -C "$recipe" config remote.origin.promisor true
git -C "$recipe" config remote.origin.partialclonefilter blob:none
git -C "$recipe" sparse-checkout set ci xcfs
git -C "$recipe" checkout --quiet --detach FETCH_HEAD

# Xcode and the recipe write generated resources and apply the pinned Mini
# project patches. Work on an owned checkout; do not modify the caller's files.
git -C "$root" -c core.sparseCheckout=false -c core.sparseCheckoutCone=false worktree add --detach "$inputs/app" "$head"
fetch "$inputs/app/SwiftTerm" "$(repo SwiftTerm)" "$swiftterm"
git -C "$inputs/app/SwiftTerm" checkout --quiet --detach FETCH_HEAD

fetch "$inputs/ios_system" "$(repo ios_system)" "$(pin ios_system)"
git -C "$inputs/ios_system" checkout --quiet --detach FETCH_HEAD
git -C "$inputs/ios_system" -c 'url.https://github.com/.insteadOf=git@github.com:' submodule update --init --depth 1

command="$inputs/WasmKitCommand"
fetch "$command" "$(repo WasmKitCommand)" "$(pin WasmKitCommand)"
git -C "$command" checkout --quiet --detach FETCH_HEAD
[[ $(git -C "$command" rev-parse HEAD:WasmKit) == "$(pin WasmKit)" ]] || fail "WasmKit gitlink does not match the lock"
[[ $(git -C "$command" config --blob HEAD:.gitmodules submodule.WasmKit.url) == "$(repo WasmKit)" ]] || fail "WasmKit repository does not match the lock"
git -C "$command" submodule update --init --recursive --depth 1

{
    printf 'Phone lane input lock (app checkout: %s):\n\n' "$head"
    jq -r 'to_entries[] | "- \(.key): `\(.value.revision)`"' "$lock"
    printf '\na-Shell-commands is a separate package producer, not linked or embedded.\n\n'
} | tee -a "$GITHUB_STEP_SUMMARY"
bash "$recipe/ci/build-process-simulator.sh" "$inputs" "$output"
