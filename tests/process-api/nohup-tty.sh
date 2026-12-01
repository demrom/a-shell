#!/bin/sh
# Run from a fresh directory with stdin, stdout, and stderr still on the terminal.
set -eu

if [ -e nohup.out ] || [ -e result ]; then
    exit 2
fi

# Exercise a native child or replace the root guest with the WASI witness.
case $# in
    1) nohup=$1; shift ;;
    3) nohup=$3; set -- "$1" "$2" ;;
    4)
        engine=$1; nohup=$2; witness=$3
        case $4 in
            direct) ;;
            direct-native) native=1 ;;
            *) exit 2 ;;
        esac
        set -- ;;
    *) printf 'Usage: %s [ENGINE LAUNCHER] NOHUP | ENGINE NOHUP WITNESS direct|direct-native\n' "$0" >&2; exit 2 ;;
esac

failed=0
status=0
if [ "${witness+x}" ]; then
    "$engine" "$witness" control || status=$?
else
    "$@" dash -c '[ -t 0 ] && [ -t 1 ] && [ -t 2 ]' || status=$?
fi
printf '%s\n' "$status" > control.status
if [ "$status" -ne 0 ]; then
    printf '2\n' > result
    exit 2
fi

status=0
# The host driver times the ordinary Mini row without starting another command on its terminal.
if [ "${native:-0}" -eq 0 ]; then
    python3 -c 'import time; print(time.monotonic_ns())' > nohup.ns
fi
if [ "${witness+x}" ] && [ "${native:-0}" -eq 0 ]; then
    "$engine" "$nohup" "$witness" || status=$?
else
    if [ "${native:-0}" -eq 1 ]; then set -- "$engine"; fi
    "$@" "$nohup" dash -c '
        [ ! -t 0 ] && [ ! -t 1 ] && [ ! -t 2 ] || exit 91
        printf "process-nohup-stdout\n"
        printf "process-nohup-stderr\n" >&2
    ' || status=$?
fi
if [ "${native:-0}" -eq 0 ]; then
    python3 -c 'import time; print(time.monotonic_ns())' >> nohup.ns
fi
printf '%s\n' "$status" > nohup.status
printf 'process-nohup-stdout\nprocess-nohup-stderr\n' > expected
if [ "$status" -ne 0 ] || ! diff expected nohup.out; then
    failed=1
fi
printf '%s\n' "$failed" > result
exit "$failed"
