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
    fork-copy|fork-server|fork-exec-group|fork-killpg|fd-flags) fixtures="$mode:$mode:0" ;;
    reexec) fixtures='fork-reexec:fork-reexec:0' ;;
    timeout|env|xargs|nice|nohup|git|make|gnu-install|gnu-env|gnu-timeout|gnu-timeout-group) fixtures= ;;
    *) printf 'Usage: %s [bootstrap|overlay|fork|fork-copy|fork-server|fork-exec-group|fork-killpg|reexec|fd-flags|timeout|env|xargs|nice|nohup|git|make|gnu-install|gnu-env|gnu-timeout|gnu-timeout-group] [wasm|wasmkit]\n' "$0" >&2; exit 2 ;;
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
    root=$PWD
    # Each member is ready before waiting. A late write proves it survived.
    member='printf "ready\n" > "$1.ready"; sleep "$2"; printf "late\n" > "$1.late"'
    dash -c "$member" dash "$root/control" 3 || return 1
    grep -qx late control.late || return 1
    dash -c "$member" dash "$root/neighbor" 5 &
    neighbor=$!
    run timeout-group "$@" 1 dash -c '
        dash -c "$2" dash "$1/grandchild" 3 &
        printf "ready\n" > "$1/child.ready"
        wait "$!"
        printf "late\n" > "$1/child.late"
    ' dash "$root" "$member"
    wait "$neighbor" || return 1
    grep -qx 124 timeout-group.status && [ ! -s timeout-group.out ] && [ ! -s timeout-group.err ] &&
        grep -qx ready child.ready && grep -qx ready grandchild.ready &&
        grep -qx late neighbor.late && [ ! -e child.late ] && [ ! -e grandchild.late ]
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
        # Install the exact hosted artifact through the stock pkg entry point.
        export PKG_SERVER="file://$PWD/catalog"
        for tool in env timeout; do
            package=gnu-$tool
            run "$package-install" dash "$APPDIR/bin/pkg" install "$package"
            payload="$HOME/Documents/bin/$package.wasm3"
            expected=$(awk -v package="$package" '$1 == package { print $2 }' expected-install.tsv)
            actual=$(sha256 "$payload" 2>/dev/null) || actual=
            if ! grep -qx 0 "$package-install.status" || [ -z "$expected" ] || [ "${actual##* }" != "$expected" ]; then
                failed=1
            fi
            printf '%s\n' "$actual" > "$package.installed.sha256"
        done
        printf '%s\n' "$failed" > result
        exit "$failed" ;;
    gnu-env|gnu-timeout|gnu-timeout-group)
        case $engines in wasm|wasmkit) ;; *) printf 'Specify one engine\n' >&2; exit 2 ;; esac
        case $mode in
            gnu-env)
                printf '%s\n' "value with spaces|a' b|" > expected-native
                run "$engines-$mode" "$engines" "$HOME/Documents/bin/gnu-env.wasm3" PROCESS_API='value with spaces' dash -c \
                    'printf "%s|%s|%s\n" "$PROCESS_API" "$1" "$2"' dash "a' b" ''
                if ! grep -qx 0 "$engines-$mode.status" || ! diff expected-native "$engines-$mode.out" || [ -s "$engines-$mode.err" ]; then
                    failed=1
                fi ;;
            gnu-timeout)
                check_timeout_sleep "$engines" "$HOME/Documents/bin/gnu-timeout.wasm3" || failed=1 ;;
            gnu-timeout-group)
                check_timeout_group "$engines" "$HOME/Documents/bin/gnu-timeout.wasm3" || failed=1 ;;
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
        run "$engine-$name" "$engine" "$PWD/${module%:*}.wasm"
        case $mode in
            bootstrap|overlay) reference='expected-worker' ;;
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
    done
done
printf '%s\n' "$failed" > result
exit "$failed"
