#!/bin/sh
# Run from a fresh directory with `dash -m`, on the live terminal.
set -m || exit 80
LC_ALL=C
export LC_ALL
[ ! -e child-ready ] || exit 80
dash -c 'printf "ready\n" > child-ready; exec sleep 5' &
child=$!
case $child in ''|0|*[!0-9]*) printf 'no background PID\n' >&2; exit 81 ;; esac
trap 'kill -KILL %1 2>/dev/null || :' EXIT
tries=0
while [ ! -s child-ready ] && [ "$tries" -lt 40 ]; do
    tries=$((tries + 1))
    sleep 0.05
done
[ -s child-ready ] || exit 82
kill -TSTP "$child" || exit 82
tries=0
while [ "$tries" -lt 40 ]; do
    jobs > stopped.out || exit 83
    grep -qi stopped stopped.out && break
    tries=$((tries + 1))
    sleep 0.05
done
[ "$tries" -lt 40 ] || exit 84
bg %1 || exit 86
fg %1 || exit 87
trap - EXIT
printf 'process-job-control-ok\n'
