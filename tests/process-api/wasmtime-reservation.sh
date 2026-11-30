#!/bin/sh
# Run from the a-Shell terminal with stock Dash and the registered wasmtime.
# The launcher controls memory pressure outside the command, not via a runtime test flag.
set -eu
mode=${1:?expected normal or limited}
guest=${2:?expected a path to wasmtime-reservation.wasm}
out=${3:?expected a fresh output directory}
case $mode in normal|limited) ;; *) exit 2 ;; esac
test -s "$guest" || exit 2
mkdir "$out"
printf 'memory-live\n' > "$out/expected"
failed=0
for round in first repeat; do
    status=0
    wasmtime "$guest" > "$out/$round.out" 2> "$out/$round.err" || status=$?
    printf '%s\n' "$status" > "$out/$round.status"
    case $mode in
        normal)
            if [ "$status" -ne 0 ] || ! diff "$out/expected" "$out/$round.out" ||
                [ -s "$out/$round.err" ]; then failed=1; fi ;;
        limited)
            if [ "$status" -eq 0 ] || [ -s "$out/$round.out" ] ||
                ! grep -Fq 'mmap failed to reserve 0x100000000 bytes' "$out/$round.err"; then failed=1; fi ;;
    esac
done
printf '%s\n' "$failed" > "$out/result"
exit "$failed"
