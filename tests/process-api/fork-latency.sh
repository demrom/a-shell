#!/bin/sh
# SPDX-License-Identifier: 0BSD
# Run from the app terminal with a fresh Documents directory as cwd.
set -eu
engine=${1-}
row=${2-}
case $engine in wasm|wasmkit) ;; *) exit 2 ;; esac
case $row in 1|8|32|dash) ;; *) exit 2 ;; esac
stage=$PWD
mkdir "$engine-$row"
cd "$engine-$row"
export FORK_LATENCY_CLOCK="$PWD/fork-clock-parent"
status=0
case $row in
    dash)
        # Keep the guest script on one line and expand it only inside Dash.
        # shellcheck disable=SC2016
        "$engine" "$stage/dash-latency.wasm" -c 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22; do value=$(true) || exit 91; test -z "$value" || exit 92; done' > stdout 2> trace || status=$?
        ;;
    *) "$engine" "$stage/fork-latency.wasm" "$row" > stdout 2> trace || status=$? ;;
esac
printf '%s\n' "$status" > status
exit "$status"
