#!/bin/sh
# SPDX-License-Identifier: 0BSD
# Run in the signed app, with dash.indexed.wasm staged in a fresh Documents directory.
set -eu
engine=${1-}
case $engine in dash|wasm-aot|wasmkit|wasm) ;; *) exit 2 ;; esac
runs=${2-20}
case $runs in ''|*[!0-9]*) exit 2 ;; esac
[ "$runs" -ge 20 ] || exit 2
selection=${3-all}
case $selection in
    all) workloads='clock cpu background substitution pipeline' ;;
    clock|cpu|background|substitution|pipeline) workloads=$selection ;;
    *) exit 2 ;;
esac
image=$PWD/dash.indexed.wasm
case $engine in wasm|wasmkit) [ -r "$image" ] || exit 2 ;; esac
out=$PWD/timing-$engine
[ "$selection" = all ] || out=$out-$selection
mkdir "$out"

invoke() {
    case $engine in
        wasm|wasmkit) "$engine" "$image" -c "$1" ;;
        *) "$engine" -c "$1" ;;
    esac
}

clock() { python3 -c 'import time; print(time.monotonic_ns())'; }

printf 'workload\trun\tnanoseconds\tstatus\n' > "$out/samples.tsv"
failed=0
for workload in $workloads; do
    case $workload in
        clock) script='' ;;
        cpu) script='i=0; while [ "$i" -lt 10000 ]; do i=$((i+1)); done; [ "$i" = 10000 ] && printf "ok\n"' ;;
        background) script='true & p=$!; [ "$p" -gt 0 ] && wait "$p" && printf "ok\n"' ;;
        substitution) script='i=0; while [ "$i" -lt 100 ]; do v=$(true); [ -z "$v" ] || exit 71; i=$((i+1)); done; printf "ok\n"' ;;
        pipeline) script='printf "P\n" | { IFS= read -r v && printf "%s\n" "$v"; } | { IFS= read -r v && [ "$v" = P ] && printf "ok\n"; }' ;;
    esac
    for run in 0 $(awk -v n="$runs" 'BEGIN { for (i = 1; i <= n; i++) print i }'); do
        # Iteration zero warms each workload. The clock row measures the
        # harness's own timestamp and shell overhead; do not subtract it.
        prefix=$out/$workload.$run
        before=$(clock)
        status=0
        if [ "$workload" != clock ]; then
            invoke "$script" > "$prefix.out" 2> "$prefix.err" || status=$?
        fi
        after=$(clock)
        printf '%s\t%s\t%s\t%s\n' "$workload" "$run" "$((after - before))" "$status" >> "$out/samples.tsv"
        if [ "$workload" != clock ]; then
            if [ "$status" -ne 0 ] || [ -s "$prefix.err" ] || [ "$(cat "$prefix.out")" != ok ]; then
                printf '%s run %s failed: status %s\n' "$workload" "$run" "$status" >&2
                failed=1
                break
            fi
        fi
    done
done
printf '%s\n' "$failed" > "$out/result"
exit "$failed"
