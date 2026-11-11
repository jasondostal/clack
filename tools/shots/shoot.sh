#!/bin/bash
# Regenerates the app screenshots in tools/shots/out/ from the booted simulator.
#
#   tools/shots/shoot.sh            # use the existing DerivedData-sim build
#   tools/shots/shoot.sh --build    # xcodegen + build first
#
# Everything runs from launch arguments (see Clack/Sources/App/LaunchOptions.swift);
# no taps, no network. Needs a booted iPhone simulator ("iPhone 18 Pro Max" by default,
# override with SIM=...).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/tools/shots/out"
SIM="${SIM:-iPhone 18 Pro Max}"
BUNDLE=dev.ducktyping.clack
SETTLE="${SETTLE:-4}"

cd "$ROOT"
if [[ "${1:-}" == "--build" ]]; then
    xcodegen generate
    xcodebuild -scheme Clack -destination "platform=iOS Simulator,name=$SIM" \
        -derivedDataPath DerivedData-sim -skipPackagePluginValidation build -quiet
fi

APP="$ROOT/DerivedData-sim/Build/Products/Debug-iphonesimulator/Clack.app"
[[ -d "$APP" ]] || { echo "no build at $APP (run with --build)" >&2; exit 1; }

DEVICE=$(xcrun simctl list devices booted | grep -F "$SIM (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[[ -n "$DEVICE" ]] || { echo "simulator '$SIM' is not booted" >&2; exit 1; }

mkdir -p "$OUT"
# Start from an empty app container so the sample hosts and known hosts are the
# only ones (the Keychain may survive this on the simulator; nothing here needs it).
xcrun simctl uninstall "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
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
# Predicted local echo: the demo echoes 30 s late and predicts meanwhile. The line it
# types again is printed for real just above, so glyphs can be compared to the pixel
# (tools/shots/align.py). The real caret (steady block) is at the prompt; only the
# predicted cursor, after the predicted text, may show.
shoot predict-portrait -demo YES -demoEchoDelay 30 -debugType 'echo predicted text'
shoot predict-flagged -demo YES -demoEchoDelay 30 -demoPredictFlagged YES -debugType 'echo predicted text'
shoot predict-landscape -demo YES -demoEchoDelay 30 -debugOrientation landscape -debugType 'echo predicted text'
shoot predict-bigfont -demo YES -demoEchoDelay 30 -debugFontSize 21 -debugType 'echo predicted text'
# Session that ended (clean exit) showing the reconnect/back panel.
shoot demo-ended -demo YES -debugType 'exit\n'
# Trust on first use: new host, then a CHANGED key (default: don't connect).
shoot hostkey-new -demo YES -demoHostKey new
shoot hostkey-changed -demo YES -demoHostKey changed
# Link-health banner: the demo link reports stalled ~1 s in (counting up), live at 25 s.
shoot link-stalled -demo YES -demoStall YES
# Password prompt for a saved password host with no saved password (no network:
# the prompt comes before connecting). Then the retry after a rejected password.
shoot password-prompt -debugSampleHosts YES -open router
shoot password-retry -demo YES -demoAuth rejected
# Hosts list (example hosts added only if the list is empty) and the host editor:
# a new host, and a saved mosh host.
shoot hosts -debugSampleHosts YES
shoot host-editor -debugSampleHosts YES -debugEditor YES
shoot host-editor-mosh -debugSampleHosts YES -debugEditor 'build box'
# Quick connect, prefilled; the "save this host?" offer after a quick session.
shoot quick-connect -debugSampleHosts YES -debugQuickConnect 'admin@[fd00::1]:2222'
shoot save-offer -debugSampleHosts YES -debugSaveOffer root@192.168.1.1
# Trusted host keys.
shoot known-hosts -debugSampleHosts YES -debugKnownHosts YES

xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true
