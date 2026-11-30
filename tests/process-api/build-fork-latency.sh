#!/bin/bash
# SPDX-License-Identifier: 0BSD
# Build the controlled fixture and an instrumented, noninteractive Dash 0.5.12.
set -euo pipefail
if [[ $# != 2 ]]; then
    echo 'usage: build-fork-latency.sh DASH_0.5.12_TARBALL NEW_OUTPUT_DIR' >&2
    exit 2
fi
: "${WASI_SDK_PATH:?WASI SDK 34 root}" "${FORK_PROFILE:?stock profile producer}" \
  "${FORK_PROFILE_EH:?profile producer with exceptions enabled}"
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
archive=$(cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
printf '6a474ac46e8b0b32916c4c60df694c82058d3297d8b385b74508030ca4a8f28a  %s\n' "$archive" | shasum -a 256 -c -
mkdir -- "$2"
out=$(cd -- "$2" && pwd)
clang=$WASI_SDK_PATH/bin/clang
overlay=$root/wasm-process
fixture=$root/tests/process-api/fork-latency.c
common=(-O2 -D_DEFAULT_SOURCE -I"$overlay/include")
asyncify=(--asyncify --pass-arg=asyncify-imports@ashell_v1.process_fork)
"$clang" "${common[@]}" -std=c17 -Wall -Wextra -Werror "$fixture" "$overlay/"{process,fork}.c \
    -Wl,--wrap=fork,--export=__stack_pointer -o "$out/fork.raw.wasm"
wasm-opt "$out/fork.raw.wasm" "${asyncify[@]}" -o "$out/fork.async.wasm"
"$FORK_PROFILE" "$out/fork.async.wasm" "$out/fork-latency.wasm"
wasm-tools validate "$out/fork-latency.wasm"

mkdir "$out/dash-build"
tar -xzf "$archive" -C "$out"
cd "$out/dash-build"
"$clang" "${common[@]}" -std=c17 -Wall -Wextra -Werror -DFORK_LATENCY_SHELL -c "$fixture" -o fork-latency.o
for name in accounts cwd fork process signals fd-flags; do
    "$clang" "${common[@]}" -DASHELL_WASI_IMAGE_EXEC -D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_GETPID \
        -c "$overlay/$name.c" -o "$name.o"
done
"$clang" "${common[@]}" -D_WASI_EMULATED_PROCESS_CLOCKS -c "$overlay/resources.c" -o resources.o
cat > wasi-dash.h <<'HEADER'
#include <sys/wait.h>
#include <unistd.h>

// Non-privileged synthetic credentials for this Preview 1 test build.
static inline uid_t getuid(void) { return 1000; }
static inline uid_t geteuid(void) { return getuid(); }
static inline gid_t getgid(void) { return 1000; }
static inline gid_t getegid(void) { return getgid(); }
// Dash 0.5.12 calls wait3 only with NULL rusage.
#define wait3(status, options, usage) waitpid(-1, (status), (options))
HEADER
# Do not force-include C declarations during Dash's builtins.def preprocessing.
printf 'main.o jobs.o bltin/test.o var.o: CPPFLAGS += -include ../wasi-dash.h\n' > objects.mk
libs='-lsetjmp -lwasi-emulated-signal -lwasi-emulated-process-clocks'
CC="$clang" CC_FOR_BUILD=cc LIBS="$libs" \
    CPPFLAGS="-I$overlay/include -D_DEFAULT_SOURCE -D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_GETPID -D_WASI_EMULATED_PROCESS_CLOCKS -DJOBS=0" \
    CFLAGS='-O2 -mllvm -wasm-enable-sjlj -mllvm -wasm-use-legacy-eh=true' \
    "$out/dash-0.5.12/configure" --host=wasm32-unknown-wasi > configure.log 2>&1
gmake -C src builtins.h nodes.h syntax.h token.h token_vars.h > generate.log 2>&1
objects=$(printf '../%s.o ' fork-latency accounts cwd fork fd-flags process signals resources)
gmake -C src -f Makefile -f ../objects.mk all-am V=1 \
    LDFLAGS='-Wl,--export=__stack_pointer,--wrap=fork,--wrap=fcntl,--wrap=chdir,--wrap=__wasilibc_find_relpath,--wrap=__wasilibc_find_relpath_alloc' \
    LIBS="$objects$libs" > build.log 2>&1
wasm-opt src/dash --enable-bulk-memory --enable-reference-types --enable-mutable-globals --enable-sign-ext \
    --enable-nontrapping-float-to-int --enable-exception-handling "${asyncify[@]}" --emit-exnref -o dash.async.wasm
"$FORK_PROFILE_EH" dash.async.wasm "$out/dash-latency.wasm"
wasm-tools validate "$out/dash-latency.wasm"
shasum -a 256 "$out/"{fork,dash}-latency.wasm
