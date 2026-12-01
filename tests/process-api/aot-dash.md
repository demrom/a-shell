# Dash AOT feasibility probe

All receipt paths are relative to the `task-sw1qf.13.54/` receipts root.

Adopt the AOT build lane for Dash 0.5.12 and use it for a separate zsh probe. The signed Simulator and iPhone fork witnesses pass after the shared null-device fix. This qualifies the lane, not the diagnostic app as a release. The initial Dash 0.5.13.6 build hit libc and exception-profile barriers.

## Source build

Build stock [Dash](https://git.kernel.org/pub/scm/utils/dash/dash.git) `v0.5.13.6` (`0a896bfccbefdd5e79ae8ef6061f7e17e20c03f4`) in a clean directory with `./autogen.sh` and out-of-tree Autoconf. For the commands below, set `ASHELL` to this checkout, `DASH_SOURCE` to the generated upstream checkout, `WASI_SDK_PATH` to SDK 34 and `OUT` to an empty absolute scratch directory. The overlay archive avoids supplying guest source to Autoconf's native build-time generators.

```sh
set -eu
cc=$WASI_SDK_PATH/bin/clang
flags="-D_DEFAULT_SOURCE -D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_GETPID -D_WASI_EMULATED_PROCESS_CLOCKS -I$ASHELL/wasm-process/include -Oz -mllvm -wasm-enable-sjlj"
mkdir -p "$OUT/overlay" "$OUT/dash"
for c in "$ASHELL"/wasm-process/*.c; do
    "$cc" $flags -DASHELL_WASI_IMAGE_EXEC -DASHELL_WASI_IMAGE_SPAWN -c "$c" \
        -o "$OUT/overlay/$(basename "$c" .c).o"
done
"$WASI_SDK_PATH/bin/llvm-ar" rcs "$OUT/overlay/libashell-process.a" "$OUT"/overlay/*.o
(cd "$DASH_SOURCE" && ./autogen.sh)
cd "$OUT/dash"
CC="$cc" CC_FOR_BUILD=cc CFLAGS="$flags" \
    LDFLAGS='-Wl,--wrap=fcntl,--wrap=chdir,--wrap=__wasilibc_find_relpath,--wrap=__wasilibc_find_relpath_alloc,--export=__stack_pointer' \
    LIBS="-L$OUT/overlay -lashell-process -lsetjmp -lwasi-emulated-process-clocks" \
    "$DASH_SOURCE/configure" --build=arm64-apple-darwin --host=wasm32-unknown-wasi --disable-memfd-create
make -j4 V=1
```

`configure` succeeded. `make` returned 2: `input.c:40:10` and `jobs.c:53:10`, `fatal error: 'termios.h' file not found`. `input.c` needs `tcgetattr` and `ICANON` even with `JOBS=0`; that switch controls Berkeley terminal job control, not all shell background jobs. Pristine `v0.5.12` (`4bbf8721a3ac6401ced6a0454956801f6ba37256`) with `-DJOBS=0 -std=gnu17` bypassed terminal headers but returned 2 at `jobs.c:1179`: undeclared `wait3`. A disposable diagnostic `wait3(status, options, NULL)` → `waitpid(-1, status, options)` mapping (non-null rusage refused) exposed the next compile errors at `main.c:160`: undeclared `getuid`, `geteuid`, `getgid`, and `getegid`. It was not integrated or counted as a supported build route. A declaration-only audit then compiled 0.5.12 through to `wasm-ld`, which confirmed missing `wait3` and all four identity symbols. Its missing `sys_siglist` is the fallback for `strsignal`; the stock SDK archive `libwasi-emulated-signal.a` already defines `strsignal`, so the next stock-lane link should include `-lwasi-emulated-signal` at configure time as well as in the build. Both upstream source trees were unchanged (`git status --porcelain` empty).

A second declaration-only audit of 0.5.13.6 disabled Berkeley job control with `JOBS=0`, used SDK 34 mmap and signal emulation, and selected the `wait3` branch for diagnosis. The untouched SDK link first reported duplicate `dup2`: SDK 34 puts `dup`, `dup2`, and `dup3` in a single archive member, where `dup` and `dup2` return `ENOTSUP`. Removing that member from a **disposable copy** for the audit exposed unresolved `tcgetattr`, `wait3`, the four identity calls, and `dup`. The `memfd_create` declaration in the SDK also conflicts with Dash's static fallback; the audit suppressed that declaration conflict with the actual memfd path disabled. No audit headers, altered libc, or switches that force feature-detection results qualify as the documented lane. With `JOBS=1`, stopped-job status and terminal foreground-group APIs are additional requirements. The existing overlay implementation of `killpg` also needed its public declaration; `fork-exec-group.c` now uses that declaration for WASI builds rather than providing its own.

## Profile gate independent of the Dash build

Use `aot-sjlj.c` with the real process overlay's `fork`. It keeps a valid `setjmp` target active across `fork`, uses `longjmp` on success and requires exit 37 for the child, 38 for the parent. The test boundary here is the compiler/profile/translator CLI and its emitted module; successful translation alone does not exercise runtime behavior. Set `PROFILE` to the locked `ashell-fork-profile` producer from a-Shell-commands `75c3b9797195143593fc229a2e9b77145f199454`, and `WASM2C` to WABT `1.0.42`. Run with Binaryen `133` and wasm-tools `1.263.0`.

```sh
compile() {
    "$WASI_SDK_PATH/bin/clang" -Oz -D_DEFAULT_SOURCE -D_WASI_EMULATED_SIGNAL \
        -D_WASI_EMULATED_GETPID -I"$ASHELL/wasm-process/include" \
        "$ASHELL/tests/process-api/aot-sjlj.c" "$ASHELL/wasm-process/fork.c" \
        -Wl,--export=__stack_pointer "$@"
}
transform() {
    wasm-opt "$1" --all-features --asyncify \
        --pass-arg=asyncify-imports@ashell_v1.process_fork -o "$2"
}

# Run the legacy and standardized EH sequences independently; some steps fail.
compile -mllvm -wasm-enable-sjlj -lsetjmp -o "$OUT/legacy.wasm"
transform "$OUT/legacy.wasm" "$OUT/legacy.async.wasm"
wasm-tools validate --features legacy-exceptions "$OUT/legacy.async.wasm"
"$PROFILE" "$OUT/legacy.async.wasm" "$OUT/legacy.indexed.wasm"
"$WASM2C" "$OUT/legacy.async.wasm" -o "$OUT/legacy.c"

compile -mllvm -wasm-enable-sjlj -mllvm -wasm-use-legacy-eh=false \
    -lsetjmp -o "$OUT/standard.wasm"
wasm-tools validate "$OUT/standard.wasm"
transform "$OUT/standard.wasm" "$OUT/standard.async.wasm"
"$WASM2C" "$OUT/standard.wasm" -o "$OUT/standard-untransformed.c"
```

| Variant | Validation | Asyncify | Indexed fork profile | `wasm2c` |
| --- | --- | --- | --- | --- |
| SDK 34 default Wasm SJLJ (legacy EH) | Transformed module valid with `legacy-exceptions` | Exit 0 | Rejected: `exceptions proposal not enabled` at offset 119 | Translated the **unindexed** module |
| SDK 34 standardized Wasm SJLJ (`try_table`) | Raw module valid by default | Aborted: `unexpected expr type` / `UNREACHABLE executed at src/passes/Flatten.cpp:231!` | Not reached | Translated the **untransformed** module |

The legacy profile validator uses `WASM2` without exceptions. An alternative pass order avoids the `Flatten` abort: run Asyncify on legacy EH, then `--translate-to-exnref` in the same Binaryen 133 invocation.

```sh
wasm-opt "$OUT/legacy.wasm" --all-features --asyncify \
    --pass-arg=asyncify-imports@ashell_v1.process_fork --translate-to-exnref \
    -o "$OUT/translated.async.wasm"
wasm-tools validate "$OUT/translated.async.wasm"
```

The stock producer still rejects the translated control. In a **scratch copy** of the pinned producer, validating with `(WasmFeatures::WASM2 | WasmFeatures::EXCEPTIONS).difference(WasmFeatures::SIMD)` allowed indexing. The current module (`31594c560d4ff1ea5e802a872987040492e2598cbddb995723f141b6dace5f82`) passed `wasm-tools validate`, `wasm2c -n sjlj`, and arm64 macOS linking. The hosted `host-sjlj.c` diagnostic copied linear memory and the three indexed mutable globals into a fresh instance and rewound each instance once. The fresh instance received fork result 0 and returned 37 via `longjmp`; the original received 17 and returned 38. Exact output is in `sjlj-host-status.log` under the receipts root. An earlier oracle expected `proc_exit(0)` and failed even though the SDK can return normally from `_start`; nonzero exit witnesses distinguish both branches.

The companion producer commit `8126ff3` makes this pass sequence available with `--standard-eh`. Its `check-sjlj.sh` verifies both hosted statuses against the exact assigned producer base and rejects legacy EH, reference tag payloads, and reference-producing catches. The table above records the historical default-mode failures; default mode is unchanged.

The hosted control handles only `proc_exit` and `process_fork`, with a supplied fork result. It proves SJLJ after a copied store, not broker admission, inherited descriptors, a real worker PID or a signed app. To reopen the Dash/zsh route, provide the missing shared POSIX APIs and prove the same continuation in the signed worker. Run F1/F2 and the Dash `$!`/pipe witness before timing it.

## Follow-up: pristine Dash 0.5.12 reaches wasm2c

Use the source build above with Dash `v0.5.12` (`4bbf8721a3ac6401ced6a0454956801f6ba37256`), `-std=gnu17 -DJOBS=0` added to `flags`, `-lwasi-emulated-signal` added to `LIBS`, and omit `--disable-memfd-create` (this release has no memfd path). `JOBS=0` disables interactive job control, not background commands or fork. Build with the shared overlay for `wait3`, process identities and descriptor duplication; do not edit the Dash source or the SDK. The upstream checkout was clean before and after `make`, which produced `src/dash` (WASM).

Run Binaryen 133 with `--all-features --disable-compact-imports --asyncify --pass-arg=asyncify-imports@ashell_v1.process_fork --translate-to-exnref`. The plain `--all-features` output used compact imports, which are outside the profile. In the standard-import output, three `catch_all_ref` handlers branch to two blocks that immediately execute `throw_ref`. The first opt-in producer rejected them. The follow-up producer `673f182` accepts only that direct rethrow shape; its fixture rejects a dropped reference, delayed rethrow, unpaired `throw_ref` and reference tag payloads, with no output artifact for those cases.

`ashell-fork-profile --standard-eh`, `wasm-tools validate`, and `wasm2c -n ashelldash` passed on the pristine build. The indexed WASM hash is `0dd03d771f4eeb9b9ba6fabf3e528da0a5918b7db774a93c195c3ad3189eecc0`; the generated `dash.c` hash is `1582c3ff649c4b0385a3fba493d909a1ad241705cd3da783e42910326699c00e`. Inputs and logs: `pristine-0512.EW84XNUv/`. This result replaces the earlier compile barrier for the 0.5.12 probe, but does not qualify the signed worker route or interactive job control.

## Embedded adapter and admission smoke

Rebuilding against the commit `ad03c3aec` overlay produced indexed image SHA-256 `600b126b9c794f3fb756b94e5798019bf225d82ff2b6efe1a06cce133dcd0da2` and arm64 Simulator object SHA-256 `11005f1d38497da5cef6bfc8aee873a3ede37cbcff37c137ded8520e316af397`. These supersede the earlier overlay build for the adapter.

Use `WasmKitCommand/aot/build-dash.sh iphonesimulator 26.5 WABT_DIR DASH_INDEXED_WASM FRAMEWORK_DIR OUTPUT_DIR` with WABT 1.0.42. `FRAMEWORK_DIR` must contain the exact `ios_system.framework` for the app build. Link the resulting archive into `WasmKitCommand` using `OTHER_LDFLAGS='$(inherited) -Wl,-force_load,/absolute/path/libashell-aot-dash.a'`. Check `_ashell_wasm_aot` and `_ashell_wasm_aot_prepare_indexed_fork` in the linked framework. The build embeds the indexed image and its digest; it does not execute machine code from the executable descriptor passed to the worker. Its fixed-table adapter rejects images whose bytecode mutates the table or segment state.

For a disposable probe app only, add the `wasm-aot` key to the selected app command dictionary with the same tuple as `wasmkit`, replacing the second string with `ashell_wasm_aot`, and copy the app's `bin/wasmkit` discovery stub to `bin/wasm-aot`. The fork worker registers the symbol from the same embedded framework. Do not register this command in a standard build that lacks the archive. Run `dash aot-dash-fork.sh` from a fresh Documents directory after staging the fixture. Require a `dash-pid` line with child status 37, `dash-inherited-pipe=P`, script exit 0, and evidence from a fresh ExtensionKit worker; the script alone cannot establish the last condition.

On arm64 Simulator the separate C command-host test ran Dash twice and verified output and status 37. The preflight fixture captured a real Dash snapshot, passed it to the worker's Swift preflight, checked digest mismatch rejection, and rewound the parent with fixture PID 17 in `$!`. That PID is synthetic.

The four disposable arm64 Simulator variants (no-AOT baseline, Dash, `fork-copy`, `fork-server`) passed `codesign --verify --deep --strict`. The baseline and Dash variants use the same Mini build, with the AOT framework and its command registration as the only intended payload changes. Total regular-file bytes rose from 509,287,515 to 511,465,596 (+2,178,081); the signed `WasmKitCommand` Mach-O rose from 5,679,152 to 7,838,144 (+2,158,992). This is bundle content size, not APFS allocation or IPA download size. Receipts: `signed-sim-variants/size-qualified.tsv`.

F1 and F2 passed in signed ExtensionKit workers. F1 printed `process-fork-copy-ok` (worker PID 85819); F2 printed `process-fork-server-ok` (worker PIDs 87658 and 87680). Both scripts returned zero with empty guest stderr. The receipts are `signed-sim-fork-copy.DIjS3Hcm` and `signed-sim-fork-server.hjDL1vvz` under the receipts root.

The initial signed Dash diagnostic showed real logical PIDs in `$!` and `read=P` in a separate pipeline, but explicit background `wait` ended in `SIGBUS` (`signed-sim-dash.nXSRyefv`). WABT 1.0.42 constructed the imported `process_wait` table entry with the address of the import-instance field rather than the imported instance. The shared overlay now passes the address of a guest-defined function to the SIGCHLD watcher (`f8ba30fa0`). Neither Dash nor WABT source was patched. The rebuilt indexed image SHA-256 is `c6faf1618c04f57c09cad8154985c6d5fb536286ccd0cd64667267fac3b6fcae`.

The corrected signed variant passed the combined Dash witness: `dash-pid=129 status=37`, `dash-inherited-pipe=P`, exit 0, and empty guest stderr. Three fresh ExtensionKit workers had OS PIDs 22373, 22413 and 22440; `$!` is the broker's real logical child PID, not an OS PID. Receipt: `signed-sim-dash.6rlaHxeY/`.

## Signed `JOBS=1` Simulator build

Build pristine Dash `v0.5.12` (`4bbf8721a3ac6401ced6a0454956801f6ba37256`) with `-std=gnu17 -DJOBS=1` and the `wasm-process` overlay and wraps above. Use `-lwasi-emulated-signal` at configure and link time. The SDK 34 build, Asyncify/standard EH translation, indexed profile, validation and wasm2c build pass without changes to the Dash checkout. The indexed image SHA-256 is `b0a7ae6aef314af05daf7a83e0ce56cdeb7cbdb4e8bb960d7292c255ec1abc63`.

Apply [`patches/wasmkit-command-guest-tty.patch`](../../patches/wasmkit-command-guest-tty.patch) to the AOT `WasmKitCommand` source at `dc490e08ed966222eaf877f55f5c382284dcaafd`. Keep its matching WasmKit API (`679b2802033584ad296ce64b447830f5d1a05a50`), applying the fixed `/dev/null` change from `b7b5f53ffc3e465a664bbbf22e20b526ea8a20ac` on top; the later WasmKit tree as a whole is not source-compatible with that AOT wrapper. Force-load the resulting Dash archive as above into the patched command framework. The patch wires WasmKit and the wasm2c adapter to the same import; WebView resolves its own guest descriptors and calls the same native terminal adapter and broker. No existing framework pin or shipped command is changed by this diagnostic build.

`process_tty` uses real descriptor termios, not the frontend's emulated `isatty` result. The host broker keeps one foreground logical group for the controlling terminal and rejects a group outside its session. These calls never pass a guest PID to Darwin `tcsetpgrp` and do not enable Darwin `ISIG`/`TOSTOP`. A standalone Simulator CLI with a real PTY passed `process-tty-simulator-ok`; the signed app returned `ENOTTY` on redirected stdin in both WasmKit and WebView. In the installed signed app, AOT Dash passed `$!`/exit 37 and inherited pipe `P` with three fresh ExtensionKit workers.

The signed app's terminal lane does **not** qualify interactive job control. With stdin still attached to the app terminal, `wasm-aot -i -m -c 'set -o; fg; bg; jobs'` reports `can't access tty; job control turned off`, `interactive on`, `monitor off`, and `fg`/`bg` have no current job. The app terminal uses streams rather than a controlling kernel PTY; the CLI PTY test does not claim to fix that transport. The host also has no stopped-child wait event for `WUNTRACED` or terminal Ctrl-Z routing to the broker group. `WIFSTOPPED` and `WSTOPSIG` are exposed so pristine Dash can compile; they do not create stopped events. No Ctrl-Z suspend/resume pass is claimed.

Paths in this paragraph are relative to the `task-sw1qf.13.57/` receipts root. Simulator diagnostic: `signed/a-Shell-mini.app` (embedded `wasm-aot`, verified with `codesign --verify --deep --strict`). The standalone guest image is `dash.indexed.wasm`. Installed component digests, the real-terminal run, redirected controls and AOT fork run are in `signed/{installed.sha256,terminal-jobs,witness,worker.log}`.

## Interim signed Simulator timings

Median elapsed time in milliseconds, with 20 measured runs after warm-up. Each completed sample had status 0, `ok` on stdout and empty stderr. Clock-control times are shown separately, not subtracted. All WASM and AOT rows use the same indexed Dash 0.5.12 image.

| Engine | Clock control | CPU loop | `true & wait` | `$(true)` ×100 | Three-stage pipeline |
| --- | ---: | ---: | ---: | ---: | ---: |
| Native Dash | 10.486 | 43.613 | Warm-up failed: empty `$!` | 14.230 | No result at 120 s in initialized terminal |
| `wasm-aot` | 10.145 | 35.541 | 285.440 | 26610.000 | 813.510 |
| `wasmkit` | 10.375 | 435.452 | 336.954 | 31280.367 | 896.809 |
| WebView `wasm` | — | 90.135 | 412.179 | 35212.043 | 1127.046 |

Raw `run/timing-*/samples.tsv`, stdout and stderr are under the receipts root in `signed-sim-dash.dXmHTKia` (native), `signed-sim-dash.tfXVEEIG` (AOT) and `signed-sim-dash.SuxAoB0c` (WasmKit). The independently bounded pipeline runs are `signed-sim-dash.ZMLyDxRh` (AOT) and `signed-sim-dash.xlJ83hei` (WasmKit). The first 180-second watchdogs fired during substitution, after 5 AOT and 3 WasmKit measured samples; those partial samples are not in the medians. The qualified substitution runs used separate 1200-second watchdogs and finished all 21 iterations, in `signed-sim-dash.dZnsaTGP` (AOT) and `signed-sim-dash.yKl1Ooru` (WasmKit). Each iteration started 100 workers. WebView used the initialized terminal on the same installed, digest-checked app; receipts are under `wasm-terminal.GqLL9G1t`. The native background and pipeline were repeated independently in that terminal (`dash-terminal.FhWQJvv0`); neither yielded a valid sample.

## Physical iPhone: signed build 621 (initial trial)

The host and three fresh worker executables were built from `062094f5a` with the process-capable `ios_system` used for the AOT wrapper. The signed diagnostic package retained unchanged `heliocron` and `zoxide` from a verified 608 seed because their raw payload pins were unavailable. The actual 621 executable and package version were read back before the run; the staged Dash digest matched the Simulator image. These were Release configuration developer-lane builds (`-Onone` for the host); the paired wrapper used the same compilation configuration with and without the AOT archive. Signed iPhoneOS bundle content was 488,346,674 → 490,504,941 bytes (+2,158,267); the signed `WasmKitCommand` Mach-O was 5,712,896 → 7,870,768 bytes (+2,157,872). The no-AOT comparison package was not installed.

Times below are medians in milliseconds over 20 valid samples; failed or unfinished warm-ups have no median. The AOT, WasmKit and WebView fork-dependent warm-ups all returned 2 with `Cannot fork`. The AOT and WasmKit logs independently show ExtensionKit worker admission returning `EPERM` before a guest child ran.

| Engine | CPU loop | `true & wait` | `$(true)` ×100 | Three-stage pipeline |
| --- | ---: | --- | --- | --- |
| Native Dash | 31.823 | Empty `$!` | 9.316 | No result at 70 s |
| `wasm-aot` | 26.487 | Cannot fork | Cannot fork | Cannot fork |
| `wasmkit` | 423.845 | Cannot fork | Cannot fork | Cannot fork |
| WebView `wasm` | 129.081 | Cannot fork | Cannot fork | Cannot fork |

A separate terminal-stream wait control also returned 1 in each guest engine. The AOT pipe/`$!` witness emitted `Cannot fork` and `herdr worker 21362 refused spawn: Operation not permitted`; it did not reach PID or pipe verification. Both WASM engines' `fork-exec-group` and `fork-killpg` fixtures returned 90 with WASI errno 63 at fork, before testing group signal delivery or wait. The fact that interpreted guests fail too makes this a blocker for the tested composition, not an AOT-specific failure. A separate pristine `JOBS=1` compile stopped at `jobs.c:53`, missing WASI `termios.h`; no signed interactive-job-control variant was produced.

After the trial, the device was restored to 2.2.2 (585). Two independent installed-app queries confirmed 585, the restored Terminal printed `DASHBASELINE585_OK`, and the lease was released.

Receipts: `phone-package-off-device/device-size.tsv`, `installed-621.json`, `launch-621.json`, `first-fork-readback`, `group-readback`, `final-621-readback`, `585-readback-1.json`, `585-readback-2.json`, and `585-health-review.typed.json` under the receipts root. The optional `JOBS=1` compiler receipt is `jobs-1-compile.log` in the same root. The stock SDK also has no definitions for `tcgetpgrp` or `tcsetpgrp` (`null-device-623/jobs-1-stock-header.log` and `jobs-1-stock-symbols.log`). This lane does not produce a signed interactive-job-control build until there is a shared WASI guest TTY ABI that implements both calls.

## Physical iPhone: signed build 622 (follow-up)

The follow-up preserves the 621 package's resources, `ios_system`, and native Dash. It replaces five executables: host, three workers and `WasmKitCommand`. The host and workers use the broker and capability code from the previously device-qualified `b81b89d03` plus the AOT dispatch from `b24f39880`; the AOT wrapper uses the saved phone-qualified WasmKit input with `wasmkit-ios-named-files.patch` verified by reverse-apply check. The unchanged Dash image SHA-256 matches the Simulator and 621 trials. The package is a diagnostic composition, not a new production pin. The paired signed 622 bundle grew from 488,356,866 to 490,515,085 bytes (+2,158,219); the wrapper Mach-O grew from 5,716,288 to 7,874,112 bytes (+2,157,824). The host Mach-Os were byte-identical after removing their signatures from copies. The no-AOT size control was not installed.

| Engine | CPU loop (ms) | `true & wait` | `$(true)` ×100 (ms) | Three-stage pipeline (ms) |
| --- | ---: | --- | ---: | ---: |
| `wasm-aot` | 26.785 | `/dev/null`: EPERM | 3403.807 | 99.849 |
| `wasmkit` | 424.177 | `/dev/null`: EPERM | 10529.819 | 196.395 |
| WebView `wasm` | 131.685 | `/dev/null`: EPERM | 13454.666 | 379.433 |

Each numeric cell is the median of 20 validated runs after warm-up. All nine warm-ups and all 180 measured runs behind the numeric cells had status 0, exact `ok` stdout and empty stderr. Native Dash results above are from 621, not a rerun on 622. The guest background warm-ups each returned 2 with empty stdout and `cannot open /dev/null: Operation not permitted`; there are no valid background medians. The combined AOT PID/wait/pipe witness also returned 2 before validating the child status. Dash 0.5.12 `src/jobs.c` opens the null device for the first background child when job control is disabled. The foreground pipeline and substitution now pass, so this is a narrower blocker than 621's worker-admission failure. Do not adopt 622: the shared runtime needs an exact null-device open. Build 623 below retests that specific failure.

After 622, restore again returned 2.2.2 (585) in two independent installed-app queries, `DASHBASELINE585_622_OK` verified the restored terminal, and the lease was released. Receipts: `follow-up-merge-check/` (`signed-diff.txt`, `device-size-622.tsv`, `size-622-diff.txt`, `622.signed.sha256`, `installed-622.json`, `launch-622.json`, `final-622-readback`, `585-readback-1.json`, `585-readback-2.json`, `585-health-review.typed.json`).

## Physical iPhone: signed build 623 (fixed null device)

Build 623 keeps the embedded Dash image and the resources, native Dash and `ios_system` from 622. The shared WASI runtime opens exactly `/dev/null` from the root preopen through a lease-bound request; it sends only the access mode, not a guest-supplied path. The signed Simulator `null-device.c` fixture passed both `wasmkit` and `wasm` inside fresh workers, covering all three access modes, EOF and discarded writes; the unchanged Simulator also passes this fixture. The behavioral RED is the physical 622 run.

| Engine | CPU loop (ms) | `true & wait` (ms) | `$(true)` ×100 (ms) | Three-stage pipeline (ms) |
| --- | ---: | --- | ---: | --- |
| Native Dash (621) | 31.823 | Empty `$!` | 9.316 | No result at 70 s |
| `wasm-aot` (622/623) | 26.785 | 62.546 | 3403.807 | 99.849 |
| `wasmkit` (622/623) | 424.177 | 95.285 | 10529.819 | 196.395 |
| WebView `wasm` (622/623) | 131.685 | 175.792 | 13454.666 | 379.433 |

All 60 measured runs and three warm-ups had status 0, exact `ok` stdout and empty stderr. The signed 623 AOT Dash witness returned status 0 and empty stderr, observed logical PID 129 in `$!`, reaped exit status 37 and read `P` from an inherited pipe. The CPU, substitution and pipeline medians above are from 622, not 623. Every numeric cell is a median of 20 valid samples. The comparison accepts the measured native background and pipeline failures as control results, not as medians. The background warm-up reports `dash: 1: [: Illegal number:` because `$!` is empty; see `dash-terminal.FhWQJvv0/background` on Simulator and `phone-package-off-device/final-621-readback/timing-dash-background` on iPhone. The public pipeline watchdogs expired at 120 s on Simulator and 70 s on iPhone.

After the trial, 2.2.2 (585) was restored and confirmed by two independent installed-app queries. The terminal printed `DASHBASELINE585_623_OK` and the lease was released.

Use the same lane to probe unmodified permissively licensed zsh sources, excluding GPL shell functions. First establish a stock-SDK build and qualify the indexed image on both WASM interpreters. Then link the image through wasm2c and require signed F1/F2, background/pipe and PID/wait witnesses on Simulator and iPhone before embedding zsh. Keep Bash as a pkg WASM guest, not linked into the app.

Receipts: `null-device-623/` (`623.signed.sha256`, `installed-623.json`, `launch-623.json`, `final-623-readback`, `background-623.tsv`, `585-readback-1.json`, `585-readback-2.json`, `585-health-review.typed.json`).
