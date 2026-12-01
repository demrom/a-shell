#!/bin/sh
# Run in a fresh a-Shell mini working directory with the fixture modules.
# Child shell snippets expand their own arguments; run invokes check_native.
# shellcheck disable=SC2016,SC2329
set -eu

mode=${1-bootstrap}
engines=${2-'wasm wasmkit'}
case $mode in
    bootstrap) fixtures=spawn:spawn-wait:0 ;;
    overlay) fixtures='spawn-c:posix-spawn:0 system:system:0 execvp:execvp:7 spawn-attributes:spawn-attributes:0' ;;
    fork) fixtures='fork-copy:fork-copy:0 fork-server:fork-server:0 fork-exec-group:fork-exec-group:0' ;;
    fork-copy|fork-server|fork-exec-group|fork-killpg|wait-job-state|fd-flags|native-fork-rejection|native-spawn-setup|resources) fixtures="$mode:$mode:0" ;;
    reexec) fixtures='fork-reexec:fork-reexec:0' ;;
    root-create) fixtures='root-create:root-create:0' ;;
    root-exec-at) fixtures='root-exec-at:root-exec-at:37' ;;
    busy-loop-signal) fixtures='busy-loop-signal:busy-loop-signal:0' ;;
    child-setup-native|child-setup-wasm|child-setup-pgroup|child-setup-session) fixtures="$mode:child-setup:0" ;;
    timeout|env|xargs|nice|nohup|git|make|gnu-install|gnu-env|gnu-timeout|gnu-timeout-group|gnu-xargs|gnu-nice|gnu-nohup|gnu-make) fixtures= ;;
    *) printf 'Usage: %s [bootstrap|overlay|fork|fork-copy|fork-server|fork-exec-group|fork-killpg|reexec|root-create|root-exec-at|busy-loop-signal|wait-job-state|fd-flags|native-fork-rejection|native-spawn-setup|resources|child-setup-native|child-setup-wasm|child-setup-pgroup|child-setup-session|timeout|env|xargs|nice|nohup|git|make|gnu-install|gnu-env|gnu-timeout|gnu-timeout-group|gnu-xargs|gnu-nice|gnu-nohup|gnu-make] [wasm|wasmkit]\n' "$0" >&2; exit 2 ;;
esac
case $engines in
    wasm|wasmkit|'wasm wasmkit') ;;
    *) printf 'Invalid engine: %s\n' "$engines" >&2; exit 2 ;;
esac

run() {
    label=$1
    shift
    python3 -c 'import time; print(time.monotonic_ns())' > "$label.ns"
    status=0
    "$@" > "$label.out" 2> "$label.err" || status=$?
    python3 -c 'import time; print(time.monotonic_ns())' >> "$label.ns"
    printf '%s\n' "$status" > "$label.status"
}

check_timeout_sleep() {
    "$@" --version > timeout.version || return 1
    grep -q 'GNU coreutils' timeout.version || return 1
    run timeout-sleep "$@" 1 sleep 5
    grep -qx 124 timeout-sleep.status && [ ! -s timeout-sleep.out ] && [ ! -s timeout-sleep.err ] || return 1
    awk 'NR == 1 { start = $1 } END { exit !(NR == 2 && $1 >= start && $1 - start < 5000000000) }' timeout-sleep.ns
}

check_timeout_group() {
    group_failed=0
    for form in foreground group; do
        if [ "$form" = foreground ]; then
            run "$form-timeout" "$@" --foreground 5 wasmkit ./timeout-group.wasm "$form" child
        else
            run "$form-timeout" "$@" 5 wasmkit ./timeout-group.wasm "$form" child
        fi
        if ! grep -qx 124 "$form-timeout.status" || [ -s "$form-timeout.out" ] || [ -s "$form-timeout.err" ] ||
            [ ! -s "$form-child.ready" ] || [ ! -s "$form-grandchild.ready" ] || [ ! -s "$form-peer.ready" ]; then
            group_failed=1
            continue
        fi
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
            [ -s "$form-peer.late" ] && break
            sleep 1
        done
        if ! read -r target_group < "$form-child.ready" ||
            ! read -r grandchild_group < "$form-grandchild.ready" ||
            ! read -r peer_group < "$form-peer.ready" ||
            [ ! -s "$form-peer.late" ] || ! read -r peer_late < "$form-peer.late" ||
            [ "$target_group" != "$grandchild_group" ] || [ "$target_group" = "$peer_group" ] ||
            [ "$peer_group" != "$peer_late" ] || [ -e "$form-child.late" ]; then
            group_failed=1
        fi
        if [ "$form" = foreground ]; then
            if [ ! -s "$form-grandchild.late" ] || ! read -r grandchild_late < "$form-grandchild.late" ||
                [ "$grandchild_group" != "$grandchild_late" ]; then
                group_failed=1
            fi
        else
            [ ! -e "$form-grandchild.late" ] || group_failed=1
        fi
    done
    return "$group_failed"
}

check_native() (
    case $1 in
        timeout)
            check_timeout_sleep timeout && check_timeout_group timeout && printf 'process-timeout-ok\n'
            ;;
        env)
            env PROCESS_API='value with spaces' dash -c 'printf "%s|%s|%s\n" "$PROCESS_API" "$1" "$2"' dash "a' b" ''
            ;;
        xargs)
            printf '"a b" "c\047d"\n' > xargs.input
            xargs -n 1 dash -c 'printf "<%s>\n" "$1"' dash < xargs.input
            ;;
        nice)
            nice -n 1 dash -c 'printf "<%s><%s>\n" "$1" "$2"' dash 'a b' ''
            ;;
        nohup)
            nohup dash -c 'kill -HUP "$$" || exit 1; printf "<%s><%s>\n" "$1" "$2"' dash 'a b' '' < /dev/null
            ;;
        git)
            export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
            git init -q repo && cd repo || return 1
            git -c user.name=Fixture -c user.email=fixture@example.invalid commit --allow-empty -qm process-git-ok || return 1
            git -c core.pager=cat log -1 --format=%s || return 1
            # log is redirected, so verify a real run-command helper via gc too.
            GIT_TRACE="$PWD/../git.trace" git gc --quiet || return 1
            grep -q 'run_command:.*pack-objects' ../git.trace || return 1
            set -- .git/objects/pack/*.pack
            [ -f "$1" ]
            ;;
        make)
            printf 'all:\n\t%s\n\t%s\n' "dash -c 'echo process-make-first'" "dash -c 'echo process-make-second'" > Makefile
            make -s
            ;;
    esac
)

printf 'process-control-ok\n' > expected-control
printf 'process-worker-ok\n' > expected-worker
failed=0
case $mode in
    gnu-install)
        # Install the exact catalog artifacts through the stock pkg entry point.
        export PKG_SERVER="file://$PWD/catalog"
        [ -s expected-install.tsv ] || exit 2
        installed=0
        for package in gnu-env gnu-timeout gnu-xargs gnu-nice gnu-nohup; do
            expected=$(awk -v package="$package" '$1 == package { print $2 }' expected-install.tsv)
            [ -n "$expected" ] || continue
            case $expected in *[!0123456789abcdef]*) failed=1; continue ;; esac
            [ "${#expected}" -eq 64 ] || { failed=1; continue; }
            payload="$HOME/Documents/bin/$package.wasm3"
            actual=
            if [ -f "$payload" ]; then actual=$(sha256 "$payload") || actual=; fi
            if [ -n "$actual" ] && [ "${actual##* }" != "$expected" ]; then
                run "$package-remove" dash "$APPDIR/bin/pkg" remove "$package"
            fi
            if [ "${actual##* }" != "$expected" ]; then
                run "$package-install" dash "$APPDIR/bin/pkg" install "$package"
                actual=
                if [ -f "$payload" ]; then actual=$(sha256 "$payload") || actual=; fi
            fi
            if [ "${actual##* }" != "$expected" ]; then
                failed=1
            fi
            printf '%s\n' "$actual" > "$package.installed.sha256"
            installed=$((installed + 1))
        done
        [ "$installed" -gt 0 ] || failed=1
        printf '%s\n' "$failed" > result
        exit "$failed" ;;
    gnu-env|gnu-timeout|gnu-timeout-group|gnu-xargs|gnu-nice|gnu-nohup|gnu-make)
        case $engines in wasm|wasmkit) ;; *) printf 'Specify one engine\n' >&2; exit 2 ;; esac
        gnu_dir=${PROCESS_TEST_GNU_DIR:-"$HOME/Documents/bin"}
        case $mode in
            gnu-make)
                payload="$PWD/gnu-make.wasm"
                run make-version "$engines" "$payload" --version
                if ! grep -qx 0 make-version.status || ! grep -qx 'GNU Make 4.4.1' make-version.out || [ -s make-version.err ]; then
                    failed=1
                else
                    chmod +x "$payload" control.wasm
                    printf 'wasm-child:\n\t%s\nnative-child:\n\t%s\n' './control.wasm' 'echo process-make-native-ok' > Makefile
                    touch -t 200001010000 Makefile
                    printf '%s\n' process-control-ok process-make-native-ok > expected-native
                    run make-recipes "$engines" "$PWD/run-on-worker.wasm" "$payload" -sk -f "$PWD/Makefile" wasm-child native-child
                    if ! grep -qx 0 make-recipes.status || ! diff expected-native make-recipes.out || [ -s make-recipes.err ]; then
                        failed=1
                    fi
                fi ;;
            gnu-env)
                printf '%s\n' "value with spaces|a' b|" > expected-native
                run "$engines-$mode" "$engines" "$gnu_dir/gnu-env.wasm3" PROCESS_API='value with spaces' dash -c \
                    'printf "%s|%s|%s\n" "$PROCESS_API" "$1" "$2"' dash "a' b" ''
                if ! grep -qx 0 "$engines-$mode.status" || ! diff expected-native "$engines-$mode.out" || [ -s "$engines-$mode.err" ]; then
                    failed=1
                fi ;;
            gnu-xargs)
                printf '"a b" "c\047d"\n' > xargs.input
                printf '%s\n' '<a b>' "<c'd>" > expected-native
                run "$engines-$mode" "$engines" "$gnu_dir/gnu-xargs.wasm3" -a "$PWD/xargs.input" -n 1 dash -c \
                    'printf "<%s>\n" "$1"' dash
                if ! grep -qx 0 "$engines-$mode.status" || ! diff expected-native "$engines-$mode.out" || [ -s "$engines-$mode.err" ]; then
                    failed=1
                fi ;;
            gnu-nice|gnu-nohup)
                payload="$gnu_dir/$mode.wasm3"
                launcher="$PWD/run-on-worker.wasm"
                run "$mode-version" "$engines" "$launcher" "$payload" --version
                if ! grep -qx 0 "$mode-version.status" || ! grep -q GNU "$mode-version.out" || [ -s "$mode-version.err" ]; then
                    failed=1
                fi
                if [ "$mode" = gnu-nice ]; then
                    run nice-before "$engines" "$launcher" "$payload"
                    run nice-adjusted "$engines" "$launcher" "$payload" -n 1 "$payload"
                    run nice-after "$engines" "$launcher" "$payload"
                    for check in nice-before nice-adjusted nice-after; do
                        if ! grep -qx 0 "$check.status"; then failed=1; fi
                    done
                    if [ -s nice-before.err ] || [ -s nice-after.err ] || ! diff nice-before.out nice-after.out; then
                        failed=1
                    fi
                    if [ "${PROCESS_TEST_NICE_EPERM:-0}" = 1 ]; then
                        # Physical iOS denies even setting the current priority in the same process.
                        if ! awk '$0 != "gnu-nice.wasm3: cannot set niceness: Operation not permitted" { bad=1 }
                                  END { exit (bad || NR != 1) }' nice-adjusted.err; then failed=1; fi
                        delta=0
                    else
                        if [ -s nice-adjusted.err ]; then failed=1; fi
                        delta=1
                    fi
                    if ! awk -v delta="$delta" 'FNR != 1 || $0 !~ /^-?[0-9]+$/ { bad=1 }
                              FILENAME == ARGV[1] { initial=$0+0 }
                              FILENAME == ARGV[2] { adjusted=$0+0 }
                              END { exit !(!bad && NR == 2 && adjusted == initial + delta) }' nice-before.out nice-adjusted.out; then
                        failed=1
                    fi
                else
                    printf '%s\n' '<a b><>' > expected-native
                    witness='printf R; read -r gate && [ "$gate" = go ] && printf "<%s><%s>\n" "$1" "$2"'
                    run nohup-control "$engines" "$launcher" --send-hup dash -c "$witness" dash 'a b' ''
                    run nohup-hup "$engines" "$launcher" --send-hup "$payload" dash -c "$witness" dash 'a b' ''
                    if ! grep -qx 129 nohup-control.status || [ -s nohup-control.out ] || [ -s nohup-control.err ] ||
                       ! grep -qx 0 nohup-hup.status || ! diff expected-native nohup-hup.out || [ -s nohup-hup.err ]; then
                        failed=1
                    fi
                fi ;;
            gnu-timeout)
                check_timeout_sleep "$engines" "$gnu_dir/gnu-timeout.wasm3" || failed=1 ;;
            gnu-timeout-group)
                check_timeout_group "$engines" "$gnu_dir/gnu-timeout.wasm3" || failed=1 ;;
        esac
        printf '%s\n' "$failed" > result
        exit "$failed" ;;
esac
if [ -z "$fixtures" ]; then
    case $mode in
        env) printf '%s\n' "value with spaces|a' b|" ;;
        xargs) printf '%s\n' '<a b>' "<c'd>" ;;
        nice|nohup) printf '%s\n' '<a b><>' ;;
        make) printf '%s\n' process-make-first process-make-second ;;
        *) printf 'process-%s-ok\n' "$mode" ;;
    esac > expected-native
    run "native-$mode" check_native "$mode"
    if ! grep -qx 0 "native-$mode.status" ||
       ! diff expected-native "native-$mode.out" || [ -s "native-$mode.err" ]; then
        printf 'native: %s failed\n' "$mode" >&2
        failed=1
    fi
    printf '%s\n' "$failed" > result
    exit "$failed"
fi
case $mode in
    child-setup-*)
        mkdir setup-child
        printf 'C\n' > setup-child/child-only
        cp child-setup-image.wasm setup-child/
        chmod +x setup-child/child-setup-image.wasm ;;
    root-exec-at)
        cp root-exec-at-image.wasm replacement
        chmod +x replacement ;;
esac
for engine in $engines; do
    run "$engine-control" "$engine" "$PWD/control.wasm"
    if ! grep -qx 0 "$engine-control.status" ||
       ! diff expected-control "$engine-control.out" ||
       [ -s "$engine-control.err" ]; then
        printf '%s\n' "$engine: control failed" >&2
        failed=1
        continue
    fi
    for fixture in $fixtures; do
        name=${fixture%%:*}
        module=${fixture#*:}
        expected=${module#*:}
        case $mode in
            child-setup-*) run "$engine-$name" "$engine" "$PWD/${module%:*}.wasm" "${mode##*-}" ;;
            root-create)
                row=$PWD
                mkdir "$engine-files"
                cd "$engine-files"
                run "$row/$engine-$name" "$engine" "$row/${module%:*}.wasm"
                cd "$row" ;;
            resources)
                set --
                if [ "${PROCESS_TEST_NICE_EPERM:-0}" = 1 ]; then set -- expect-priority-eperm; fi
                run "$engine-$name" "$engine" "$PWD/${module%:*}.wasm" "$@" ;;
            *) run "$engine-$name" "$engine" "$PWD/${module%:*}.wasm" ;;
        esac
        if [ "$mode" = busy-loop-signal ]; then
            if ! grep -qx 0 "$engine-$name.status" || [ -s "$engine-$name.err" ] ||
               ! awk '
                 NR == 1 && /^signal 2 handler exit 81 in [0-9]+ ns$/ && $7 > 0 && $7 < 2000000000 { saw_interrupt = 1 }
                 NR == 2 && /^signal 15 handler exit 82 in [0-9]+ ns$/ && $7 > 0 && $7 < 2000000000 { saw_terminate = 1 }
                 NR == 3 && /^process-busy-loop-signal-ok$/ { saw_success = 1 }
                 END { exit !(saw_interrupt && saw_terminate && saw_success && NR == 3) }
               ' "$engine-$name.out"; then
                printf '%s: %s failed\n' "$engine" "$name" >&2
                failed=1
            fi
            continue
        fi
        case $mode in
            bootstrap|overlay) reference='expected-worker' ;;
            root-create)
                # The physical app need not grant sandboxed diff access to /dev/null.
                reference='expected-empty'
                : > "$reference"
                printf 'process-root-create-ok\n' > expected-created
                if ! diff expected-created "$engine-files/root-created.txt"; then failed=1; fi ;;
            root-exec-at)
                reference='expected-fixture'
                printf 'ER\n' > "$reference" ;;
            child-setup-*)
                reference='expected-fixture'
                printf 'process-child-setup-ok\n' > "$reference" ;;
            *)
                reference='expected-fixture'
                printf 'process-%s-ok\n' "$name" > "$reference"
                ;;
        esac
        if ! grep -qx "$expected" "$engine-$name.status" ||
           ! diff "$reference" "$engine-$name.out" ||
           [ -s "$engine-$name.err" ]; then
            printf '%s: %s failed\n' "$engine" "$name" >&2
            failed=1
        fi
        if [ "$mode" = resources ]; then
            python3 -c 'import os; assert os.stat("masked-file").st_mode & 0o777 == 0o400' || failed=1
            rm -f masked-file
        fi
    done
done
printf '%s\n' "$failed" > result
exit "$failed"
