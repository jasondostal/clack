#!/bin/bash
# Regenerates the app screenshots in tools/shots/out/ from the booted simulator, for
# both candidate palettes (a- and b- prefixed files), then the comparison sheets.
#
#   tools/shots/shoot.sh            # use the existing DerivedData-sim build
#   tools/shots/shoot.sh --build    # xcodegen + build first
#   PALETTES=a tools/shots/shoot.sh # one palette only
#
# Everything runs from launch arguments (see Clack/Sources/App/LaunchOptions.swift);
# no taps, no network. Needs a booted iPhone simulator ("iPhone 18 Pro Max" by default,
# override with SIM=...). The comparison sheets need Python 3 with Pillow (PYTHON=...).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/tools/shots/out"
SIM="${SIM:-iPhone 18 Pro Max}"
BUNDLE=dev.ducktyping.clack
SETTLE="${SETTLE:-4}"
PALETTES="${PALETTES:-a b}"
PYTHON="${PYTHON:-python3}"
XL=(-UIPreferredContentSizeCategoryName UICTContentSizeCategoryAccessibilityXXXL)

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

# shoot <name> <launch args...>   (uses $P, the palette)
shoot() {
    local name="$P-$1"; shift
    xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl launch "$DEVICE" "$BUNDLE" -palette "$P" "$@" >/dev/null
    sleep "$SETTLE"
    xcrun simctl io "$DEVICE" screenshot "$OUT/$name.png" >/dev/null 2>&1
    echo "$OUT/$name.png"
}

for P in $PALETTES; do
    # --- Hosts (phase 1) ---
    # First launch: no hosts (this deletes any saved ones, so it goes first).
    shoot hosts-empty -debugFreshHosts YES
    shoot hosts-empty-xl -debugFreshHosts YES "${XL[@]}"
    # Example hosts (added only if the list is empty) as cards, with last-connected times.
    shoot hosts -debugSampleHosts YES
    shoot hosts-xl -debugSampleHosts YES "${XL[@]}"
    # The "save this host?" offer after a quick session.
    shoot save-offer -debugSampleHosts YES -debugSaveOffer root@192.168.1.1
    shoot settings -debugSampleHosts YES -debugSettings YES

    # --- Host editor (phase 1) ---
    shoot editor -debugSampleHosts YES -debugEditor YES
    shoot editor-mosh -debugSampleHosts YES -debugEditor 'build box'
    # user@host:port pasted into Hostname is split; the bad port shows after Save.
    shoot editor-error -debugSampleHosts YES -debugEditor YES -debugEditorFill 'admin@nas.local:99999' -debugEditorSave YES
    # Keyboard up on the last field: it scrolls into view above the keyboard.
    shoot editor-keyboard -debugSampleHosts YES -debugEditor 'build box' -debugEditorFocus command
    shoot editor-xl -debugSampleHosts YES -debugEditor 'build box' "${XL[@]}"

    # --- Terminal, session bar, key row (phase 1) ---
    # Portrait, soft keyboard up with the accessory row; typed input echoes.
    shoot terminal -demo YES -debugType 'ls -la | grep ~/src\nsize\n'
    shoot terminal-landscape -demo YES -debugOrientation landscape -debugType 'size\n'
    # Key row states: a key held down, ctrl latched for one key, ctrl locked, and the
    # symbol strip scrolled in (fades on both sides, resting on whole keys).
    shoot keys-pressed -demo YES -debugKeyPress '|'
    shoot keys-latched -demo YES -debugCtrl oneShot -debugKeyPress left
    shoot keys-locked -demo YES -debugCtrl locked
    shoot keys-strip -demo YES -debugStripOffset 5
    # Connecting: the steps, held at sign-in. Then a failed attempt, and a clean exit.
    shoot connecting -demo YES -debugConnectHold authenticating
    shoot connect-failed -demo YES -debugConnectHold fail
    shoot ended -demo YES -debugType 'exit\n'
    # Link-health banner: the demo link reports stalled ~1 s in (counting up), live at 25 s.
    shoot stalled -demo YES -demoStall YES

    # --- Predicted local echo (checked with align.py) ---
    # The demo echoes 30 s late and predicts meanwhile. The line it types again is
    # printed for real just above, so glyphs can be compared to the pixel. The real
    # caret (steady block) is at the prompt; only the predicted cursor may show.
    shoot predict-portrait -demo YES -demoEchoDelay 30 -debugType 'echo predicted text'
    shoot predict-flagged -demo YES -demoEchoDelay 30 -demoPredictFlagged YES -debugType 'echo predicted text'
    shoot predict-landscape -demo YES -demoEchoDelay 30 -debugOrientation landscape -debugType 'echo predicted text'
    shoot predict-bigfont -demo YES -demoEchoDelay 30 -debugFontSize 21 -debugType 'echo predicted text'

    # --- Not restyled yet (phase 2), still checked for coherence ---
    # Trust on first use: new host, then a CHANGED key (default: don't connect).
    shoot hostkey-new -demo YES -demoHostKey new
    shoot hostkey-changed -demo YES -demoHostKey changed
    # Password prompt for a saved password host with no saved password (no network:
    # the prompt comes before connecting). Then the retry after a rejected password.
    shoot password-prompt -debugSampleHosts YES -open router
    shoot password-retry -demo YES -demoAuth rejected
    shoot quick-connect -debugSampleHosts YES -debugQuickConnect 'admin@[fd00::1]:2222'
    shoot known-hosts -debugSampleHosts YES -debugKnownHosts YES
done

xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true

if [[ "$PALETTES" == "a b" ]]; then
    "$PYTHON" "$ROOT/tools/shots/compare.py" "$OUT" || echo "comparison sheets skipped (needs Pillow)" >&2
fi
