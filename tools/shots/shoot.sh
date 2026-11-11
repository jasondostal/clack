#!/bin/bash
# Regenerates the app screenshots in tools/shots/out/ from the booted simulator.
#
#   tools/shots/shoot.sh            # use the existing DerivedData-sim build
#   tools/shots/shoot.sh --build    # xcodegen + build first
#
# Everything runs from launch arguments (see Splice/Sources/App/LaunchOptions.swift);
# no taps, no network. Needs a booted iPhone simulator ("iPhone 18 Pro Max" by default,
# override with SIM=...).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/tools/shots/out"
SIM="${SIM:-iPhone 18 Pro Max}"
BUNDLE=dev.ducktyping.splice
SETTLE="${SETTLE:-4}"

cd "$ROOT"
if [[ "${1:-}" == "--build" ]]; then
    xcodegen generate
    xcodebuild -scheme Splice -destination "platform=iOS Simulator,name=$SIM" \
        -derivedDataPath DerivedData-sim -skipPackagePluginValidation build -quiet
fi

APP="$ROOT/DerivedData-sim/Build/Products/Debug-iphonesimulator/Splice.app"
[[ -d "$APP" ]] || { echo "no build at $APP (run with --build)" >&2; exit 1; }

DEVICE=$(xcrun simctl list devices booted | grep -F "$SIM (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[[ -n "$DEVICE" ]] || { echo "simulator '$SIM' is not booted" >&2; exit 1; }

mkdir -p "$OUT"
xcrun simctl install "$DEVICE" "$APP"
# Skip iOS's one-time keyboard tutorial, which would cover the keyboard.
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true

# shoot <name> <launch args...>
shoot() {
    local name="$1"; shift
    xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl launch "$DEVICE" "$BUNDLE" "$@" >/dev/null
    sleep "$SETTLE"
    xcrun simctl io "$DEVICE" screenshot "$OUT/$name.png" >/dev/null 2>&1
    echo "$OUT/$name.png"
}

# Terminal, portrait, soft keyboard up with the accessory row; typed input echoes.
shoot demo-portrait -demo YES -debugType 'ls -la | grep ~/src\nsize\n'
# Same session rotated.
shoot demo-landscape -demo YES -debugOrientation landscape -debugType 'size\n'
# Session that ended (clean exit) showing the reconnect/back panel.
shoot demo-ended -demo YES -debugType 'exit\n'
# Trust on first use: new host, then a CHANGED key (default: don't connect).
shoot hostkey-new -demo YES -demoHostKey new
shoot hostkey-changed -demo YES -demoHostKey changed
# Hosts list (example hosts added only if the list is empty) and the host editor.
shoot hosts -debugSampleHosts YES
shoot host-editor -debugSampleHosts YES -debugEditor YES

xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true
