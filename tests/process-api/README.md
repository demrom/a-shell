# Process API regression

The entry point is the regular a-Shell mini terminal. The guest starts a Dash child that writes `process-worker-ok` and exits 7. Use `dash` here: a-Shell's `sh` dispatch does not provide Dash's `exit` builtin. The guest checks the encoded child status and exits 0. The test checks the guest status, exact stdout and empty stderr. A plain Preview 1 guest checks each engine separately so an unavailable backend is not mistaken for a process regression.

Prepare both fixtures and copy them with `check.sh` into a fresh app Documents subdirectory:

```sh
wasm-tools parse tests/process-api/control.wat -o control.wasm
wasm-tools parse tests/process-api/spawn-wait.wat -o spawn-wait.wasm
```

Wait for the mini terminal, then enter these as separate commands, pressing Return after each line:

```sh
cd ~/Documents/process-check
dash check.sh
```

The script saves `*.out`, `*.err`, `*.status` and two monotonic timestamps (`*.ns`) for each invocation. `result` is `0` only when both controls and both process checks pass. On a shared Mac, check the artifact's `WasmServerPort` before starting WebView; a port collision can fail even the plain Preview 1 control.

To exercise the same public behavior through the libc overlay instead of direct imports, use stock WASI SDK 34:

```sh
for fixture in posix-spawn system execvp spawn-attributes; do
    "$WASI_SDK_PATH/bin/clang" -O2 -std=c17 -Wall -Wextra -Werror \
        -I wasm-process/include "tests/process-api/$fixture.c" \
        wasm-process/process.c -o "$fixture.wasm"
    wasm-tools validate "$fixture.wasm"
done
```

Copy those modules, `control.wasm` and `check.sh` into a separate fresh Documents subdirectory. Run `dash check.sh overlay` in that directory. It checks both engines. All four fixtures require exactly `process-worker-ok` on stdout and empty stderr. `posix-spawn` and `system` verify the encoded child exit 7 and then exit 0; the shim does not yet implement POSIX signal-mask changes around `system()`.

The `execvp` fixture requires guest exit 7 and no return from `execvp` after admission. This compatibility path does not preserve a native PID or promise POSIX delivery of signals while waiting. Admission errors return to the guest; after admission, exit 125 denotes a wait or transport failure.

The `spawn-attributes` fixture accepts GNU's `POSIX_SPAWN_USEVFORK` hint without changing worker creation. Unsupported flags fail at `posix_spawnattr_setflags` without changing the stored flags.

For a focused WebView mailbox regression off-device, run `node tests/process-api/webview-mailbox.cjs APP_BUNDLE SPAWN_WAIT_WASM`. Use the unpacked a-Shell mini bundle for its Wasmer dependencies. The test executes both repository browser scripts, rejects stale legacy open and termination messages, and injects a late WebKit prompt completion; pass `APP_BUNDLE` again as the scripts directory to test the scripts installed in that bundle. You can also pass `execvp.wasm` as the guest, a scripts directory and `7` as the expected status to verify that `proc_exit` produces no diagnostic. Neither test replaces the live WebKit run.

## WebView descriptor boundary

`node tests/process-api/webview-fd.cjs RESOURCES GUEST_WASM [pipe|popen|table|errors|flags]` runs the actual worker, page scripts and bundled Wasmer. Only the outer WebKit prompt is stubbed. Use `Resources_mini` and `Resources` to check both vendored bundles. The `pipe` row takes the compact descriptor ABI WAT smoke; `popen` takes the compiled `popen.c` overlay guest. Build `webview-fd-table.c` with the same overlay for `table`: it checks that a path-only preopen uses a path stat rather than a fake host FD, then opens an ordinary file after a pipe was duplicated over stdin and checks that neither stdout nor stderr is replaced. `errors` takes `webview-fd-errors.c` and requires a malformed pipe reply to publish no guest FDs and a close error to release the guest FD slot. The Node rows do not prove Swift host I/O or ExtensionKit admission.

For the `flags` row, build `fd-flags.c` with `wasm-process/process.c`, `wasm-process/fd-flags.c`, `-I wasm-process/include`, and `-Wl,--wrap=fcntl` using WASI SDK 34. This opts the guest into `ashell_v1.process_fd_flags`; do not link the wrapper into guests that must run on older engines. Stock WASI libc pretends every FD is `FD_CLOEXEC` and ignores `F_SETFD`. The fixture checks real slot flags, `EBADF`, `dup2` alias independence, slot reuse, and Preview 1 renumber. For a live candidate on both engines, stage this module as `fd-flags.wasm` beside `control.wasm` and run `dash check.sh fd-flags`. The row does not test exec or claim that the exec loader consumes these flags. WASI SDK 34 also lacks a usable `O_CLOEXEC`; use `F_SETFD` for this fixture.

## `popen` and `pclose`

`tests/process-api/popen.c` uses only POSIX calls. Once the FD path is implemented, build it with the same overlay and run it in both engines. It requires the child output and EOF from `popen("…", "r")`, an encoded exit 7 from `pclose`, and exactly `process-popen-ok` on guest stdout with guest exit 0. Stock SDK 34 cannot build it: with the wait header supplied, `popen` and `pclose` are undeclared. This is not part of the spawn/wait preview.

## Signal an owned worker

Build `signal-wait.wasm` from `signal-wait.wat` with `wasm-tools parse`, and build `kill.c` with the overlay command above plus `-D_WASI_EMULATED_SIGNAL -lwasi-emulated-signal`. Run each in a separate terminal command under both engines. Expect `process-signal-ok` or `process-kill-ok`, guest status 0 and empty stderr, before the worker's ten-second sleep could finish. The libc row distinguishes termination by SIGTERM from a normal exit of 143.

`kill` accepts a positive PID returned to the current guest. Signal 0 probes the child without changing its state, including after completion but before reap. SIGHUP, SIGINT, SIGQUIT, SIGKILL and SIGTERM request broker cancellation; they do not run a signal handler in the child. Acknowledged cancellation produces a signaled wait status, and reap removes the guest's ownership. Unsupported signals and process groups fail with ENOTSUP, invalid signals with EINVAL, and unowned PIDs with ESRCH. The worker bridge does not deliver signals to guest handlers, provide SIGCHLD notifications, or implement process groups.

## Guest alarm and signal masks

WASI SDK 34's `-lwasi-emulated-signal` exports `signal` and `raise` but has no `sigaction`, masks, `alarm` or `sigsuspend`. Build the opt-in overlay and fixture with the stock SDK:

```sh
"$WASI_SDK_PATH/bin/clang" -O2 -std=c17 -Wall -Wextra -Werror \
    -D_WASI_EMULATED_SIGNAL -I wasm-process/include \
    tests/process-api/signal-mask.c wasm-process/signals.c \
    -lwasi-emulated-signal -o signal-mask.wasm
```

Run `wasm ./signal-mask.wasm` and `wasmkit ./signal-mask.wasm` as separate mini terminal commands. Both must print exactly `process-signal-mask-ok` with status 0 and empty stderr. The fixture checks delivery during `sigsuspend`, the mask inside the handler, restoring the caller's mask and cancelling an alarm.

State is local to the guest. Alarm delivery is cooperative at signal calls, not asynchronous during arbitrary code or I/O. Link `process.c` and `signals.c` together for the `waitpid(WNOHANG)`/`sigsuspend` pattern: a miss arms the last requested child (or any owned child for PID -1). Readiness schedules one guest SIGCHLD without consuming the wait result. `wait-peek.c` checks the raw ABI and `wait-signal.c` checks the POSIX loop; both expect their named marker, status 0 and empty stderr. There is no signal when an unarmed child completes. Separate positive-PID misses replace the previous watch; use `waitpid(-1, ..., WNOHANG)` for an any-child watch. `sigsuspend` returns ENOTSUP when there is no deliverable source.

For readiness error isolation, build `signal-pending.c` with `-D_WASI_EMULATED_SIGNAL`, `process.c` and `signals.c`. Run `node --no-warnings tests/process-api/signal-pending-host.cjs signal-pending.wasm`. The harness uses real Preview 1 and a broker boundary that returns `EIO` from PEEK. Expect `process-signal-pending-ok`, status 0, and empty stderr: an expired alarm interrupts suspend before polling the child, the next suspend reports the still-armed PEEK error, and successful unmask delivers a second pending alarm without leaking the probe's errno. This does not send or subscribe to host signals, stop or resume guests, or queue real-time signals.

## Preview 1 account lookup

`accounts.c` supplies an empty POSIX account database: WASI Preview 1 exposes no account names, so user/group lookup by name or numeric ID returns NULL without changing errno. Build `tests/process-api/accounts.c` with `wasm-process/accounts.c` and the overlay include path; the result has no a-Shell host imports and must print `process-accounts-empty-ok`, status 0 and empty stderr.

## Restricted `fork` and `vfork`

Use stock SDK 34 and Binaryen 133. Build single-threaded wasm32 C modules with the fork overlay and export the compiler stack pointer before transforming all paths that can reach `process_fork`:

```sh
for fixture in fork-exec fork-grown plain-fork fork-exec-rejected; do
    "$WASI_SDK_PATH/bin/clang" -O2 -std=c17 -Wall -Wextra -Werror \
        -I wasm-process/include "tests/process-api/$fixture.c" \
        wasm-process/process.c wasm-process/fork.c -Wl,--export=__stack_pointer -o "$fixture.raw.wasm"
    wasm-opt "$fixture.raw.wasm" --asyncify --pass-arg=asyncify-imports@ashell_v1.process_fork \
        -o "$fixture.wasm"
    wasm-tools validate "$fixture.wasm"
done
```

The first row checks child-only `close` and `dup2`, a native worker's output through a pipe and EOF, and wait status 7. Expect `process-fork-child` and `process-fork-parent` in that order. The second exercises the WasmKit copy path after guest memory has grown, the scoped parent/child identities, and isolation before `execvp`. Expect `process-fork-grown-ok`. The third attempts child output and exit without exec. It must print only `process-plain-fork-unsupported`. The fourth tries to exec an empty executable name, which the broker rejects before admission, then calls `_exit(127)`. Expect `process-fork-exec-rejected`: the resumed parent sees `EINVAL`, not plain `fork`'s `ENOTSUP` or a child with status 127. A command not found after admission instead returns a worker PID and is reported through wait status 127; admission is not an executable lookup. Run each module separately via `wasm` and `wasmkit`; all four need status 0 and empty stderr.

The parent is suspended during the child prelude. The prelude inherits private linear memory (up to 32 MiB) and borrows FD identities for local `close`/`dup2`; only final stdio is handed to a worker. No writes or unrelated process calls are allowed from the prelude. An admitted exec transfers the actual worker PID to the parent, and ordinary wait consumes that worker. Without exec the parent gets ENOTSUP; a rejected admission is not a manufactured child status. This is not arbitrary process cloning, native `fork`, or a shared-stack `vfork`. Only the SDK stack pointer and linear memory are copied; modules with other mutable WebAssembly globals, mutated indirect tables, shared memory or threads are outside this ABI. Prelude identity values are guest-local and cannot be signaled; process groups remain unsupported.

To check `sigset_t` through the public `<pthread.h>` and `<signal.h>` headers even when a replacement `<stdint.h>` re-enters the SDK typedef header:

```sh
"$WASI_SDK_PATH/bin/clang" -std=c17 -Wall -Wextra -Werror -D_WASI_EMULATED_SIGNAL \
    -I tests/process-api/recursive-headers -I wasm-process/include \
    -fsyntax-only tests/process-api/sigset-include.c
```

## Worker descriptor admission

On macOS, build and run `worker-descriptors.m` against Foundation to check the descriptor adoption used by both direct and nested worker replies:

```sh
clang -fobjc-arc -Wall -Wextra -Werror -Wno-nullability-completeness -framework Foundation \
    tests/process-api/worker-descriptors.m -o worker-descriptors
./worker-descriptors "${TMPDIR:-/tmp}/ashell-worker-fd.XXXXXX"
```

Expect `process-worker-descriptors-ok`, status 0 and empty stderr. Invalid slot mappings or unavailable descriptors must not publish a partial result. A test-local `RLIMIT_NOFILE` forces the second duplication to fail and checks that the first descriptor is released. The test also checks aliases to an unlinked file, shared offsets, and close-on-exec transport flags independent of guest flags. The same fixture also sends four capabilities over two actual Foundation NSXPC connections: aliases to the unlinked file (shared `O_NONBLOCK`, offsets 1→2→3) and aliases to a pipe writer (no EOF until the second receiver-owned writer closes). Only guest slots and per-entry flags are serialized; decoded `NSFileHandle` objects supply the real descriptors. Both interfaces must allow `NSFileHandle` inside the array; a default interface turns this nested capability request into a transport failure. This is a wire-shape test, not adoption by a production runner or signed ExtensionKit qualification.

## Worker-backed fork acceptance

The `fork-copy.c`, `fork-server.c`, and `fork-exec-group.c` fixtures specify behavior that the restricted prelude above does not implement. The source is shared by native and WASM builds; keep the private worker's normal command entry point and run its registered fixture from the terminal. A macOS C build is only a control, not a worker qualification; the group fixture needs `dash` on PATH.

- `fork-copy` requires a real child with copied global, stack and heap values, an inherited pipe, exit 3, and unchanged parent state.
- `fork-server` requires two independent children to progress after the parent has returned from both forks. Each serves a pipe request and returns its own status. Parent suspension cannot pass this row.
- `fork-exec-group` requires the child to become a process group leader, perform child-only FD setup and exec Dash, then be signaled and reaped by negative PGID. A second reap must report `ECHILD`.

Build the baseline payloads with the restricted-fork compilation commands above, substituting these fixture names and adding `-D_WASI_EMULATED_SIGNAL`. This intentionally does not enable a new fork implementation. Copy the three resulting modules, `control.wasm`, and `check.sh` to a fresh Documents subdirectory and run `dash check.sh fork` there under an outer timeout. The same runner checks future worker-backed payloads: each engine must print exactly `process-<fixture>-ok` with no stderr and status 0. The pre-change baseline instead writes its first fork failure with `errno=58` and exits 90 on each engine. Do not count this as acceptance.

## Re-exec after a failed `execve`

`fork-reexec.c` builds two command images. Build the parent named `fork-reexec` with the ordinary compiler invocation, and build its replacement image, `fork-reexec-image`, from the same source with `-DPROCESS_REEXEC_IMAGE`. On Unix, put the parent in a fresh directory, make a `reexec-child/` subdirectory, and place `fork-reexec-image` **only** in that subdirectory. Run `./fork-reexec` from the parent directory under an external watchdog. Do not precreate `cwd-witness` or `fork-reexec-missing`. For the a-Shell case, resolve `./fork-reexec-image` to the signed replacement fixture **from** `reexec-child/`; a missing replacement image is not a valid negative test. Build `fork-reexec.wasm` using the same command and profile as the fork fixtures, with the `fork-reexec.c` parent and `-D_WASI_EMULATED_GETPID` so the SDK declares `getpid` without a diagnostic. The `fork.c` overlay supplies the actual symbol: do not link the SDK's placeholder `-lwasi-emulated-getpid`. Stage `control.wasm`, `fork-reexec.wasm`, and the runner; use `dash check.sh reexec` under the same external watchdog.

For a new worker candidate, link **both** F4 images with `wasm-process/fd-flags.c` and `-Wl,--wrap=fcntl`. Run Asyncify and the indexed profile producer on the parent; leave the replacement as an ordinary Preview 1 command. Confirm both images import `ashell_v1.process_fd_flags` and record their hashes. Use the older, unwrapped images only to reproduce the frozen pre-fork RED; their stock libc cannot prove descriptor flag semantics.

Both engines must report exact `process-fork-reexec-ok`, empty stderr and status 0. The child sees `ENOENT` from the first `execve` and writes `E` over FD 50. The replacement image only writes `R` on FD 50 after checking the same child PID, the close-on-exec FD 51, explicit `envp` without the parent's sentinel, the unusual independent `argv[0]`, and the empty argument. The child changes cwd before either exec and creates a relative `cwd-witness` after the rejection. The replacement reads that witness from the same cwd. The parent requires both pipe bytes and EOF, reaps this child exactly once with an ordinary exit 127, and checks the witness is visible in `reexec-child/` and absent from its own cwd. A broker rejection delivered to the parent, exit 127 without both markers, or an additional logical PID cannot pass. The separate `umask` and `execvp` PATH/EACCES/ENOEXEC cases are not covered here.

## WasmKit directory capability diagnostic

Build `wasmkit-preopen.c` with WASI SDK 34, no process overlay. In a host SPI harness, open the guest preopen `cap` in slot 3 before renaming its host directory. Put `R` in the original directory's `input`, rename the directory, then recreate the original path with the decoy byte `X`. Hand the source bridge's snapshot to a fresh bridge. Actual Preview 1 `fd_prestat_get`, `fd_prestat_dir_name`, and `path_open` must find `cap` and return `R`, producing `process-wasmkit-rename-preopen-ok`. This is a capability identity check, not a signed worker test. The `typed-preopen` mode of `broker-admission.m` separately exercises both XPC hops: it verifies the exact guest label, the renamed open directory, and rejection of a non-directory handle, embedded NUL and final-hop truncation. The descriptor-only take and exec APIs refuse an annotated table rather than drop its metadata. A directory-aware WasmKit command installs the transferred preopens at their exact slots instead of reopening its default `/`; the older unannotated path is unchanged. The `typed-exec-preopen` mode separately starts a registered native image on that worker, attempts a malformed and an absent replacement, then retries successfully with the same logical PID. It requires the retained directory's exact label and identity, the CLOEXEC directory's handle and metadata to be absent, and one terminal reap. `typed-exec-preopen-empty` closes every inherited directory and requires the exact-table marker to survive. Compile the guest with `-DEXPECT_NO_PREOPEN` to verify that a marker-only receipt returns `EBADF` from `fd_prestat_get(3)` rather than recreating `/`. WebView adoption and guest exec are separate checks.

## WasmKit image-switch diagnostic

Build `wasmkit-exec-at.c` and `wasmkit-exec-at-replacement.c` with WASI SDK 34, without the libc process overlay. Run the first with the WasmKit command in a local host harness that presents a renamed open directory in guest slot 3. Under the open directory, place the second as executable `replacement`, malformed bytes as executable `junk`, a valid module without `_start` as executable `no-entry`, and a copy of the replacement without execute bits as `no-exec-mode`. Leave `absent` missing and set `EXEC_AT_OLD=old` in the runner environment. The named `process_exec_at` import uses a guest directory slot and a relative path separate from argv; its vector entries are wasm32 `(pointer,length)` pairs. Require stdout `ER\n`, ordinary command status 127, and the same runner. `E` comes from the old image after ENOENT, two ENOEXEC cases, and EACCES. The old guest then sets its cwd with `process_chdir_at`, checks that rejected changes leave it intact, and replaces itself relative to the private cwd. `R` requires literal argv, ordered explicit envp (including duplicate names), closed stdin, removal of CLOEXEC FDs 3 and 51, and retained FD 50. It also requires Preview 1 `path_open` to read byte `R` from `input` relative to the pinned directory (the decoy pathname contains `X`), while `fd_close` rejects the cwd selector. This is a WasmKit-local switch of standalone modules, not libc `chdir` or `execve`, F4 fork/reap, WebView, or signed-worker coverage.

Build `wasmkit-posix-exec.c` with `wasm-process/process.c`, `-I wasm-process/include`, and `-DASHELL_WASI_IMAGE_EXEC` for the libc path variant. The same host fixture labels FD 3 `cap` and supplies an original directory, a decoy, and the same candidate images. Test both the direct variant and `-DEXEC_WITH_PATH` (define that flag for both the caller and replacement). The POSIX caller exercises direct absolute/relative paths, a slash bypassing PATH, missing candidates, empty PATH components, EACCES, and ENOEXEC. Both variants must emit `ER\n` and return 127. The opt-in currently requires an already pinned cwd for relative paths, only admits standalone WASM images, and does not implement the execvp interpreter fallback or enable the lane for shipped packages.

For the libc cwd variant, additionally compile both caller and replacement with `-DEXEC_WITH_LIBC_CWD`, link `wasm-process/cwd.c`, and pass `-Wl,--wrap=chdir -Wl,--wrap=__wasilibc_find_relpath -Wl,--wrap=__wasilibc_find_relpath_alloc`. Now the guest calls ordinary `chdir` and `open`. Both old and replacement images must read `R` using the same private cwd, despite FD 3 closing on exec. A failed `chdir` must leave that cwd intact. Relative `mkdir`, `symlink`, `readlink`, `rename`, `unlink`, and `rmdir` must operate within the pinned directory, and a parent escape must return EPERM instead of touching the host cwd. Place a one-byte regular file named `metadata-only` with mode `000` in the open directory. Require `stat` to read its metadata, to follow confined symlinks, and to reject an absolute symlink target with EPERM; `lstat` must still report that link itself. `fchdir`, `getcwd`, and relative timestamps and hard links are not qualified.

Build `wasmkit-initial-cwd.c` with `wasm-process/cwd.c` and the same three linker wraps. Supply a typed root with an already-open cwd, a marker-only exact preopen trailer, and no guest directory slots. Open the directory before moving it and placing an `input` file containing `X` at the old path; the moved directory contains `R`. The guest must emit `R` without any `chdir` or guest preopen, and FD 3 must be vacant after closing the input. The companion `typed-root` and `typed-preopen` broker rows verify the native cwd duplicate against that same rename/decoy distinction through both wire hops.

## WebView opened preopen diagnostic

Build `webview-preopen.c` with WASI SDK 34 and run `node tests/process-api/webview-fd.cjs Resources_mini GUEST.wasm preopen` (repeat with `Resources`). The runner selects its `ownedPreopens` option, acquires two directory handles through the process mailbox and exposes `.` and `/` as guest labels. The guest verifies descriptor stat, confined relative open/stat, rejected parent escape, close and stale-slot rejection. Unimplemented path calls in this lane refuse rather than calling the legacy ambient filesystem hooks. The matching host fixture moves an open cwd and creates a decoy to verify the Darwin boundary independently. This lane remains opt-in until the rest of the path operations and exact worker snapshot adoption are wired; the ordinary shell launch is unchanged.

Build `webview-file-offset.c` and select the runner's `offset` mode for the native-offset diagnostic. It opens a regular file through a preopen, duplicates it, and checks that reads and writes advance one shared offset while `pread`/`pwrite` leave it unchanged. `seek` and `tell` preserve `9007199254740993` exactly through the generation-scoped mailbox. The actual Darwin host fixture checks the same native offset behavior separately from the Wasmer projection.

## Worker-local admission diagnostic

`worker-parked-start.m` links the real `herdr_pane.m` and a separate macOS-built private `ios_system` dylib (`aa652e283d29faca006b7cb672e9c1ef3eec19ac` or compatible). Use the unused UIKit declaration shim from the existing host-only worker tests. Keep the runtime in a separate image as on iOS: both it and the runner export a Dash foreground callback, so statically combining them causes a duplicate symbol. Add `parked-start-fixture = [MAIN, parked_start_fixture, "", no]` to `commandDictionary.plist` in the probe executable's resource directory.

Run the probe under an external watchdog with a fresh absolute cwd different from the launcher's cwd. It checks no output before commit, a second admission returning `EBUSY`, abort/release without a file marker, cwd restoration after cleanup, repeated commit including after exit, output and EOF, and immediate launch status 3. Require `process-parked-start-ok` and exit 0 (runtime logs are on stderr). This exercises runner ownership, not XPC, inherited FD transfer, typed spawn, or fork.

For the next boundary, link `native-deps/herdr-parallel-port/worker-temp-test.m` with `Worker.m`, `herdr_pane.m`, and the same separate runtime. Add `worker-temp-fixture = [MAIN, worker_temp_fixture, "", no]` to its `commandDictionary.plist`. Run `timeout 12s <worker-test> <fresh-absolute-Documents-dir> drop`, then again with `commit` and a different directory. Both use the real `HerdrPaneWire` over Foundation XPC. Require status 0 and `process-worker-wire-drop-ok` (invalidated while parked, EOF/no marker) or `PASS: worker TMPDIR in libc and command environment, tmpfile roundtrip, Darwin user temp` (actual commit, marker/output/EOF/status, duplicate commit after exit). This test has no ExtensionFoundation lease or first-hop broker; it does not qualify either on iOS. The separate `reconnect` mode intentionally discards the first commit receipt and waits for the real command's marker and output. It opens a second pane connection using the original request UUID; the current pane protocol returns `ESRCH`, fixture status 10. This is a RED for recovering an outcome from the pane service; a new pane connection must not be granted the old connection's authority. Recovery belongs to the authenticated host broker, not to a worker-local UUID by itself.

`broker-admission.m` links `RemotePane.m`, `Worker.m`, the worker runner, the unused UIKit shim and the separate private runtime. In this in-process Foundation fixture only, prefix the `herdr_pane_*`, `herdr_worker_pane_*` and `ashell_pane_*` symbols defined by the worker runner when compiling it and `Worker.m`, so host and worker copies do not collide. Register `broker-admission-fixture = [MAIN, broker_admission_fixture, "", no]`. Run under `timeout 12s` with a disposable absolute home containing an empty `Documents/`; repeat with `legacy` and a different home. `process-broker-admission-ok` checks that a failed preparation has no effects, a different broker scope gets `ESRCH`, a replacement connection to the original broker scope recovers the discarded commit receipt, and exit 3 is visible while a writer still holds the output socket open. Invalidate the worker connection after observing exit, then require exactly one of two racing reaps to recover 3 from the broker. The legacy control prints `process-broker-legacy-ok`. Both runs exit 0 and write exactly one `B` in `Documents/worker-entered`. Fixture stderr contains runtime logs. The host resolves receipts by request UUID but publishes the logical PID only on commit. The owner consumes a POSIX wait status by PID; a different scope cannot reap it, and later receipt queries return the same PID even after reap. This test is the broker-wire boundary: it does not establish libc or WASM calls using that namespace on a signed app. A separate `drop-worker-reply` variant invalidates the final-hop connection after the real runner exits, before returning its commit reply and before the host ever polls the job. Expect status 0, exact `process-broker-final-hop-status-ok` and a single `B`. The original broker recovers the worker's claim and reaps exit 3 once from a dedicated completion socket even though the extra stdout writer is still open. `executor-death` injects a raw kernel `SIGKILL` wait status at the platform observer boundary before the runner can report; reap must return that signal once. `death-unobserved-status` supplies liveness only; reap must return `-EPIPE` without consuming a fabricated status. Both exit 0 with `process-broker-executor-death-ok`; neither injects a guest-friendly exit 137. `drop-before-claim` cuts the connection before the worker can claim; `invalid-completion` substitutes `/dev/null` for the completion writer. Both must print `process-broker-preclaim-release-ok` and exit 0, with no guest marker, a stable refusal after reconnect and exactly one lease disconnect. `wrong-peer-pid` changes just the prepare reply's PID. Require `process-broker-peer-refusal-ok`, status 0, no guest marker, `EPROTO`, no observation call and one disconnect: the host must use the authenticated XPC peer, not trust the integer in the reply. `reconnect-lease` uses the endpoint actually passed to the parked worker. Require `process-broker-lease-reconnect-ok` and status 0: a replacement connection to that endpoint gets the same refusal record, an unrelated scope cannot see it, and closing the lease breaks existing connections and makes that endpoint unusable. The fixture accepts either NSXPC interruption or invalidation for loss of the active connection, then independently probes the stale endpoint.

The same broker fixture's `typed-root` mode uses the private runtime with `ios_check_registered_worker_image` and `ios_spawn_registered_worker_root`. Compile the runner with the additional `herdr_worker_pane_prepare_registered` symbol prefix. Expect `process-broker-typed-root-ok`, status 0 and one `B` in `moved/worker-entered`, not in the replacement `Documents/`. A non-directory FD used as cwd must fail with `ENOTDIR`, and a final-hop directory swapped after the matching bookmark was generated must fail with `ESTALE`. An absent image must fail before claim without a logical PID or guest effects. A valid `MAIN` image runs only after commit, sees the literal executable-independent argv (including an empty argument) and explicit envp, and reports real exit 127 exactly once. This is the macOS two-hop typed lane for already-loaded native images. The runner enters the inherited open directory; the matching bookmark carries its sandbox grant. The runtime handoff reads two aliases of an unlinked file from guest slots 50 and 51, preserving the offset and `O_NONBLOCK` while keeping guest `FD_CLOEXEC` separate from transport CLOEXEC. A short output array does not consume the descriptors; a successful take transfers ownership once. Duplicate slots reject before observation. The test calls the runtime handoff API, not unmodified native `read(50, …)` or a WASM FD table. Unloaded frameworks and engine integration are not covered.

The `typed-exec` mode runs two registered, already-loaded images in the same typed worker lease. The first calls `ios_execve`, receives `ENOENT` for an absent image, `EINVAL` for malformed environment metadata and `EAGAIN` when all private PID slots are occupied. It releases those slots and writes `E` before retrying. The new runtime thread is parked before the old image is relinquished. The replacement sees the same logical PID, exact argv/envp, inherited cwd and only the non-CLOEXEC descriptor, then writes `R` and exits 127. The caller checks `ER`, EOF on both streams, the PID witness, one worker observation and one reap. After taking ownership, ordinary `ios_execve` refuses with `ENOTSUP`; the runtime must supply its complete live extra-FD table. `typed-exec-live-fds` changes the inherited slots to 60 and 61, checks that a duplicate slot and an absent image leave the original aliases usable, then retries. The new image sees only slot 60 and reads from the offset advanced by the old image. This local diagnostic covers already-loaded fixed images only. It does not validate raw native `fork`, POSIX guest FD numbers, executor migration or the public F4 fixture on either engine.

`worker-observer.swift` checks the public Swift/C observation bridge in `Host.swift`: run the linked host fixture both normally and with `delay`, under `timeout 8s`. An unknown connection must return `ESRCH` and a blocked main actor must return `ETIMEDOUT`; a nonpositive PID returns `EINVAL`. Require `process-worker-observer-ok` and `process-worker-observer-deadline-ok`, respectively, with empty stderr and status 0. Link `RemotePane.m` and the separate runtime as above, bridge `PaneWire.h`, and compile in the private mini's Swift 5 mode. For the host-only fixture, the unused UI `TermControlService` may trap if called. The `executor` and `executor signal` variants start disposable real macOS processes and prove the watch receives raw normal status `37 << 8` and real `SIGTERM`, respectively, without relying on the broker fixture. Both require `process-executor-status-ok`, empty stderr and status 0. No ExtensionKit worker is launched; device sandbox permission to obtain `NOTE_EXITSTATUS` is a separate requirement.

`fork-nested-alias.c` is the native continuation oracle. Build it with stock Clang (`-std=c17 -O2 -Wall -Wextra -Werror`), then run it with one offset argument (`2`, `4` or `6`) in a fresh working directory under `timeout 10s`. The parent and child must preserve a live interior alias across both nested calls, rendezvous over inherited pipes, and observe independent writes. Require status 0, exact `process-fork-nested-alias-ok`, empty stderr, and a single `B` in `fork-nested-entered`; any replay tries to recreate the marker. The same source builds with the Preview 1 overlay and Binaryen 133 (`--asyncify --pass-arg=asyncify-imports@ashell_v1.process_fork`) and translates with WABT 1.0.42. Source or object compilation does not count as running it in distinct signed workers.

## Interrupt a guest with a live worker

Build `cancel-spawn.wasm` with `wasm-tools parse tests/process-api/cancel-spawn.wat -o cancel-spawn.wasm`. Copy it to a fresh Documents subdirectory, `cd` there in the mini terminal, and run `wasmkit ./cancel-spawn.wasm`. Without interruption, confirm the worker writes `ready` to `process-cancel-started` and then `leaked` to `process-cancel-leaked` after 10 seconds. This is the delivery control, not a failure.

Repeat in a second fresh subdirectory. After `process-cancel-started` contains `ready`, press Ctrl-C in the mini terminal before the 10 seconds elapse. Confirm the terminal accepts another command and `process-cancel-leaked` is still absent after the control's deadline. Both the start marker and successful interrupt are required; a missing leaked marker on its own does not pass.
