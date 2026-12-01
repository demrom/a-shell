#!/bin/sh
set -eu
case ${1-} in wasm|wasmkit) engine=$1 ;; *) exit 2 ;; esac
cd "${0%/*}"
printf 'inherited stdin\n' > input
printf 'native-exec-stderr\n' > expected.err
status=0
"$engine" ./root-native-exec.wasm < input > "$engine.out" 2> "$engine.err" || status=$?
printf '%s\n' "$status" > "$engine.status"
[ "$status" -eq 42 ] && diff expected.err "$engine.err" && awk '
    NR == 1 && $0 ~ /^[0-9]+$/ && $0 + 0 >= 128 { pid = $0 }
    NR == 2 && $0 ~ /^[0-9]+$/ && pid == $0 { same = 1 }
    END { exit !(NR == 2 && same) }
' "$engine.out"
