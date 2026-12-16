#!/bin/sh
# Run the Rex integration suite through a disposable loopback sshd on a Mac.
# The remote needs a previously trusted SSH login, Rex and a POSIX shell.
# Usage: tools/test-rex/run.sh [--ui] user@test-host
# CLACK_REX_UI_DEFAULT=mosh exercises the Open with path on a Mosh profile.
set -eu
umask 077
profile=${CLACK_REX_UI_DEFAULT:-rex}
case "$profile" in rex|mosh) ;; *) echo "Expected a rex or mosh profile" >&2; exit 2 ;; esac
ui=false
if [ "${1:-}" = --ui ]; then ui=true; shift; fi
[ "$#" = 1 ] || { echo "usage: $0 [--ui] user@test-host" >&2; exit 2; }
target=$1
case "$target" in -*|'') echo "expected an SSH host" >&2; exit 2 ;; esac
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d /tmp/clack-rex.XXXXXXXX)
# Derive a safe, fresh path here. Never evaluate a path supplied by the host.
remote=/tmp/clack-rex-$(uuidgen)
started=false
device=
remote_shell() {
    ssh -S "$work/login" -oBatchMode=yes -oStrictHostKeyChecking=yes -T "$target" "$@"
}
cleanup() {
    if [ -n "$device" ]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device" || echo "Could not remove test simulator $device" >&2
    fi
    "$root/tools/test-sshd/stop.sh" "$work/sshd"
    if [ "$started" = true ]; then
        # The wrapper always specifies our own private Unix socket, including
        # for stop. Never run an unqualified "rex server stop".
        remote_shell "test -x $remote/rex-test && $remote/rex-test server stop && rm -rf $remote" ||
            echo "Could not clean up the test server under $remote" >&2
    fi
    ssh -S "$work/login" -O exit "$target" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

ssh -S "$work/login" -oBatchMode=yes -oStrictHostKeyChecking=yes -MNf "$target"
remote_shell "sh -se -- $remote" <<'SETUP'
umask 077
dir=$1
mkdir "$dir"
cat > "$dir/rex-test" <<'WRAPPER'
#!/bin/sh
set -eu
dir=$(dirname "$0")
if command -v rex >/dev/null 2>&1; then exe=rex; else exe=$HOME/.local/bin/rex; fi
exec "$exe" --autostart=false --server "unix://$dir/server.sock" "$@"
WRAPPER
chmod 700 "$dir/rex-test"
touch "$dir/empty.lua"
if ! "$dir/rex-test" server start --restore=false --state-dir "$dir/state" --config "$dir/empty.lua"; then
    rm -rf "$dir"
    exit 1
fi
SETUP
started=true

# Only the throwaway loopback identity is passed to the suite. The local
# sshd cannot start a shell, forward a port or run arbitrary test commands.
printf '%s\n' "$target" > "$work/target"
cat > "$work/relay" <<RELAY
#!/bin/sh
exec /usr/bin/ssh -T -S "$work/login" -oBatchMode=yes -oStrictHostKeyChecking=yes "\$(cat "$work/target")" "$remote/rex-test __internal dial-stdio"
RELAY
chmod 700 "$work/relay"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
CLACK_TEST_SSHD_EXTRA_CONFIG="ForceCommand $work/relay
DisableForwarding yes" "$root/tools/test-sshd/start.sh" "$work/sshd" "$port" >/dev/null
export CLACK_REX_TEST_PORT=$port CLACK_REX_TEST_USER="$(id -un)" CLACK_REX_TEST_KEY="$work/sshd/id_ed25519"
CLACK_REX_TEST_FINGERPRINT=$(ssh-keygen -lf "$work/sshd/host_key.pub" | awk '{print $2}')
export CLACK_REX_TEST_FINGERPRINT
cd "$root/ClackCore"
swift test --filter ClackRexTests
if [ "$ui" = true ]; then
    # Keep the long-directory controls testable even if the core tests
    # cleaned up all their sessions. These sessions create no extra PTYs.
    for label in Alpha Beta Gamma Delta; do
        remote_shell "$remote/rex-test api call session.create '{\"label\":\"$label\",\"initial_windows\":[]}'" >/dev/null
    done
    cd "$root"
    xcodegen generate
    device=$(xcrun simctl create "Clack Rex fixture" "${CLACK_REX_DEVICE_TYPE:-iPhone 17 Pro}")
    xcrun simctl bootstatus "$device" -b
    build() {
        xcodebuild -scheme Clack -project Clack.xcodeproj -configuration Debug \
            -derivedDataPath "$root/DerivedData-sim" -destination "id=$device" \
            -skipPackagePluginValidation -parallel-testing-enabled NO \
            -only-testing:ClackUITests/RexLiveUITests "$@"
    }
    build build-for-testing

    # The temporary key goes directly to the debug seed hook. Pass only
    # public metadata to XCTest. Check the fingerprint in the trust dialog.
    bundle=dev.ducktyping.clack
    xcrun simctl install "$device" "$root/DerivedData-sim/Build/Products/Debug-iphonesimulator/Clack.app"
    SIMCTL_CHILD_CLACK_DEBUG_KEY="$(cat "$CLACK_REX_TEST_KEY")" \
        xcrun simctl launch "$device" "$bundle" -debugSync off -debugNoAutoResume YES \
            -debugSeedHost "Studio,127.0.0.1,$port,$CLACK_REX_TEST_USER,$profile"
    container=$(xcrun simctl get_app_container "$device" "$bundle" data)
    n=0
    until grep -q 'Studio' "$container/Library/Application Support/Clack/hosts.json" 2>/dev/null; do
        n=$((n + 1))
        [ "$n" -lt 100 ] || { echo "Could not seed simulator" >&2; exit 1; }
        sleep 0.2
    done
    xcrun simctl terminate "$device" "$bundle"
    export TEST_RUNNER_CLACK_REX_UI_FINGERPRINT="$CLACK_REX_TEST_FINGERPRINT"
    export TEST_RUNNER_CLACK_REX_UI_DEVICE="$device"
    export TEST_RUNNER_CLACK_REX_UI_DEFAULT="$profile"
    build test-without-building > "$work/ui.log" 2>&1 || { tail -100 "$work/ui.log"; exit 1; }
    tail -16 "$work/ui.log"
    grep -q 'testRexPreviewSecondWindowAndColdReturn.*passed' "$work/ui.log" ||
        { echo "The live UI test did not run" >&2; exit 1; }
fi
