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
# Keys outlive an uninstall in the simulator's keychain: start from none, or keys from
# earlier debug runs turn up in the Keys shot.
xcrun simctl keychain "$DEVICE" reset >/dev/null 2>&1 || true
xcrun simctl install "$DEVICE" "$APP"
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 \
    --wifiBars 3 --cellularBars 4 --operatorName "" >/dev/null 2>&1 || true

CAPTURES=()
# shot <file name> <palette a|b> <launch args...>
shot() {
    local name="$1" palette="$2"; shift 2
    xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl launch "$DEVICE" "$BUNDLE" -debugSync off -debugNoAutoResume YES -debugSteadyCursor YES -palette "$palette" "$@" >/dev/null
    sleep "$SETTLE"
    xcrun simctl io "$DEVICE" screenshot --type=png "$OUT/$name.png" >/dev/null 2>&1
    CAPTURES+=("$OUT/$name.png")
    echo "$OUT/$name.png"
}

OPEN3=(-debugSampleHosts YES -debugDemoHosts YES -debugOpenSessions 'build box,nas,pi' -debugAttention nas)

# 1. A session: ls -la in the demo, keyboard up with the keycap row.
shot 01-terminal a -demo YES -debugType 'clear\nls -la\n'
# 2. Predictive echo: typing shows (underlined) before the slow server answers; the bolt is filled.
SETTLE=7 shot 02-predictive-echo a -demo YES -demoEchoDelay 30 -demoPredictFlagged YES -debugType 'echo predicted text'
# 3. Several sessions: the hosts screen with the open-sessions strip, previews and OPEN pills.
SETTLE=8 shot 03-sessions a "${OPEN3[@]}" -debugShowSession hosts
# 4. The session menu: switch, Find, Files, Compose, New session, End session.
SETTLE=10 shot 04-session-menu a "${OPEN3[@]}" -debugShowSession 'build box' -debugSessionMenu YES
# 5. Find in the scrollback: match count, every match highlighted.
SETTLE=10 shot 05-find a -demo YES -debugType 'scrollback 3000\n' -debugFind error -debugFindStep 25
# 6. Files: the SFTP browser on the demo tree.
shot 06-files a -debugFiles YES
# 7. Snippets: the picker over a session.
SETTLE=10 shot 07-snippets a -demo YES -debugType 'clear\nls\n' -debugSnippetPicker YES
# 8. A new server's key to check before trusting it.
shot 08-host-key a -demo YES -demoHostKey new
# 9. Keys: the keys panel (placeholder keys; two hosts use the first).
shot 09-keys a -debugSampleHosts YES -debugSampleKeys YES -debugKeys YES
# 10. Themes: Settings in Slate, the second theme.
shot 10-themes b -debugSampleHosts YES -debugSettings YES -debugSettingsSection top

xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true

swift "$ROOT/tools/shots/store-png.swift" "${CAPTURES[@]}"
