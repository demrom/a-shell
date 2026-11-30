#!/bin/sh
# Run from a fresh directory with stdin, stdout, and stderr still on the terminal.
set -eu

if [ -e nohup.out ] || [ -e result ]; then
    exit 2
fi

# A command prefix such as wasm ./run-on-worker.wasm is optional.
case $# in
    1) nohup=$1; shift ;;
    3) nohup=$3; set -- "$1" "$2" ;;
    *) printf 'Usage: %s [ENGINE LAUNCHER] NOHUP\n' "$0" >&2; exit 2 ;;
esac

failed=0
status=0
"$@" dash -c '[ -t 0 ] && [ -t 1 ] && [ -t 2 ]' || status=$?
printf '%s\n' "$status" > control.status
if [ "$status" -ne 0 ]; then
    printf '2\n' > result
    exit 2
fi

status=0
python3 -c 'import time; print(time.monotonic_ns())' > nohup.ns
"$@" "$nohup" dash -c '
    [ ! -t 0 ] && [ ! -t 1 ] && [ ! -t 2 ] || exit 91
    printf "process-nohup-stdout\n"
    printf "process-nohup-stderr\n" >&2
' || status=$?
python3 -c 'import time; print(time.monotonic_ns())' >> nohup.ns
printf '%s\n' "$status" > nohup.status
printf 'process-nohup-stdout\nprocess-nohup-stderr\n' > expected
if [ "$status" -ne 0 ] || ! cmp expected nohup.out; then
    failed=1
fi
printf '%s\n' "$failed" > result
exit "$failed"
