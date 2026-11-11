#!/bin/bash
# The App Store screenshot set (docs/store/screenshots.md): raw simulator captures, no
# frames or captions, demo and sample data only (example.net / .local names, the demo
# session, the in-memory demo file tree, placeholder keys). Runs from launch arguments
# like shoot.sh, so it needs a Debug build.
#
#   DEVICE=<udid> APP=<path to Debug-iphonesimulator/Clack.app> tools/shots/store.sh [out dir]
#
# DEVICE must be a booted simulator of the size you are shooting (an iPhone 18 Pro Max
# for the 6.9-inch set). Default out dir: docs/store/screenshots/iphone-6.9.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${1:-$ROOT/docs/store/screenshots/iphone-6.9}"
APP="${APP:-$ROOT/DerivedData-sim/Build/Products/Debug-iphonesimulator/Clack.app}"
BUNDLE=dev.ducktyping.clack
SETTLE="${SETTLE:-5}"
: "${DEVICE:?set DEVICE to the UDID of a booted simulator}"
[[ -d "$APP" ]] || { echo "no build at $APP" >&2; exit 1; }

mkdir -p "$OUT"
xcrun simctl uninstall "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl install "$DEVICE" "$APP"
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 \
    --wifiBars 3 --cellularBars 4 --operatorName "" >/dev/null 2>&1 || true

# shot <file name> <palette a|b> <launch args...>
shot() {
    local name="$1" palette="$2"; shift 2
    xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl launch "$DEVICE" "$BUNDLE" -palette "$palette" "$@" >/dev/null
    sleep "$SETTLE"
    xcrun simctl io "$DEVICE" screenshot --type=png "$OUT/$name.png" >/dev/null 2>&1
    echo "$OUT/$name.png"
}

# 1. Saved hosts as cards: SSH and mosh, a startup command, last connected.
shot 01-hosts a -debugSampleHosts YES
# 2. A session: ls -la in the demo, keyboard up with the keycap row.
shot 02-terminal a -demo YES -debugType 'clear\nls -la\n'
# 3. Predictive echo: typing shows (underlined) before the slow server answers; the bolt is filled.
shot 03-predictive-echo a -demo YES -demoEchoDelay 30 -demoPredictFlagged YES -debugType 'echo predicted text'
# 4. Files: the SFTP browser on the demo tree.
shot 04-files a -debugFiles YES
# 5. Snippets: the picker over a session.
shot 05-snippets a -demo YES -debugType 'clear\nls\n' -debugSnippetPicker YES
# 6. Keys: the keys panel (placeholder keys; two hosts use the first).
shot 06-keys a -debugSampleHosts YES -debugSampleKeys YES -debugKeys YES
# 7. The link drops (as mosh sees it): the session stays, the bar counts the silence.
#    (The host key card, -demoHostKey new, is the better shot once its Cancel button
#    lays out again: see docs/store/screenshots.md.)
shot 07-link-stalled a -demo YES -demoStall YES -debugType 'ls\n'
# 8. Themes: Settings in Slate, the second theme.
shot 08-themes b -debugSampleHosts YES -debugSettings YES

xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true
