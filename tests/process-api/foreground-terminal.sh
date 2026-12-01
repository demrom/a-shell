#!/bin/bash
# Run against a booted, focused, locally signed Simulator composition.
set -euo pipefail
export LC_ALL=C
if [[ $# != 6 ]]; then
    printf 'usage: bash %s SIMULATOR BUNDLE wasm|wasmkit DASH.wasm CHILD.wasm RECEIPTS\n' "$0" >&2
    exit 2
fi
sim=$1 bundle=$2 engine=$3 image=$4 child=$5 receipts=$6
case $engine in wasm|wasmkit) ;; *) exit 2 ;; esac
fixtures=$(cd -- "$(dirname -- "$0")" && pwd)
app=$(xcrun simctl get_app_container "$sim" "$bundle" app)
data=$(xcrun simctl get_app_container "$sim" "$bundle" data)
codesign --verify --strict --deep "$app"
trial=foreground-$engine-$$
sandbox=$data/Documents/$trial
mkdir "$receipts" "$sandbox"
archive() {
    rc=$?
    cp "$sandbox"/* "$receipts/" || :
    exit "$rc"
}
trap archive EXIT
cp "$fixtures/foreground-job.guest" "$sandbox/foreground.guest"
cp "$image" "$sandbox/dash.wasm"
cp "$child" "$sandbox/blocked-job.wasm"
chmod +x "$sandbox/blocked-job.wasm"
shasum -a 256 "$sandbox/dash.wasm" "$sandbox/blocked-job.wasm" > "$receipts/fixtures.sha256"
printf '%s\n' 'cd "${0%/*}" || exit 125' \
    "$engine ./dash.wasm -im foreground.guest > shell.out 2> shell.err" \
    'printf "%s\n" "$?" > shell.status' > "$sandbox/run.sh"

wait_file() {
    gtimeout 8 bash -c 'until [ -s "$1" ]; do sleep .04; done' _ "$sandbox/$1"
}
axe type "dash ~/Documents/$trial/run.sh" --layout us --udid "$sim"
axe key 40 --udid "$sim"
wait_file ready
start=$(gdate +%s%N)
axe key-combo --modifiers 224 --key 29 --udid "$sim"
wait_file jobs.stopped
stopped=$(gdate +%s%N)
wait_file jobs.running
test "$(<"$sandbox/bg.status")" = 0
test ! -s "$sandbox/fg.status"
touch "$sandbox/release"
wait_file fg.status
done_at=$(gdate +%s%N)
wait_file shell.status
awk -v s="$start" -v t="$stopped" -v e="$done_at" \
    'BEGIN{if (!(s<t && t<e)) exit 1; printf "ctrl-z to jobs %.6fs; ctrl-z to fg completion %.6fs\n",(t-s)/1e9,(e-s)/1e9}' \
    > "$receipts/elapsed"
grep -Ei '^monitor +on$' "$sandbox/guest.options"
awk '
    NR == 1 { pid = $3; stopped = ($4 == "Stopped") }
    NR == 2 { resumed = ($3 == pid && $4 == "Running") }
    END { exit !(NR == 2 && pid ~ /^[1-9][0-9]*$/ && stopped && resumed) }
' "$sandbox/jobs.stopped" "$sandbox/jobs.running"
test "$(<"$sandbox/foreground.stop")" = 148
test "$(<"$sandbox/fg.status")" = 42
test "$(<"$sandbox/shell.status")" = 0
test -f "$sandbox/jobs.final" && test ! -s "$sandbox/jobs.final"
