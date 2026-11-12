#!/bin/bash
# Regenerates the app screenshots in tools/shots/out/ from the booted simulator, for
# both themes (a- graphite and b- slate prefixed files), checks the prediction
# overlay's alignment (align.py), then draws the comparison sheets
# (compare-hosts-terminal.png, compare-editor-keys.png, compare-phase2.png).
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
    "$PYTHON" "$ROOT/tools/icon/make_icon.py" --preview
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

    # --- Phase 2: panels over the terminal ---
    # Trust on first use: new host, then a CHANGED key (default: don't connect), its
    # second step (the destructive key revealed), and at the largest text size.
    shoot hostkey-new -demo YES -demoHostKey new
    shoot hostkey-changed -demo YES -demoHostKey changed
    shoot hostkey-changed-confirm -demo YES -demoHostKey changed -debugHostKeyConfirm YES
    shoot hostkey-changed-xl -demo YES -demoHostKey changed "${XL[@]}"
    # Password prompt for a saved password host with no saved password (no network:
    # the prompt comes before connecting). Then the retry after a rejected password.
    shoot password-prompt -debugSampleHosts YES -open router
    shoot password-retry -demo YES -demoAuth rejected
    shoot password-retry-xl -demo YES -demoAuth rejected "${XL[@]}"

    # --- Phase 2: panels from the hosts list ---
    shoot quick-connect -debugSampleHosts YES -debugQuickConnect 'admin@[fd00::1]:2222'
    shoot quick-connect-bad -debugSampleHosts YES -debugQuickConnect 'admin@nas.local:99999'
    shoot quick-connect-xl -debugSampleHosts YES -debugQuickConnect 'admin@[fd00::1]:2222' "${XL[@]}"
    shoot known-hosts -debugSampleHosts YES -debugKnownHosts YES
    shoot known-hosts-forget -debugSampleHosts YES -debugForgetHost nas.local
    shoot known-hosts-xl -debugSampleHosts YES -debugKnownHosts YES "${XL[@]}"
    # Keys: example keys (placeholder text) with build box and pi using one.
    shoot keys -debugSampleHosts YES -debugSampleKeys YES -debugKeys YES
    shoot keys-delete -debugSampleHosts YES -debugSampleKeys YES -debugKeyDelete 'laptop ed25519'
    shoot keys-xl -debugSampleHosts YES -debugSampleKeys YES -debugKeys YES "${XL[@]}"
    shoot key-import -debugSampleHosts YES -debugKeyImport YES
    shoot key-import-bad -debugSampleHosts YES -debugKeyImport bad
    shoot key-import-filled -debugSampleHosts YES -debugKeyImport filled
    shoot hosts-reorder -debugSampleHosts YES -debugReorder YES
    shoot hosts-delete -debugSampleHosts YES -debugDeleteHost nas
    # The theme changes in place: Settings opens in this theme, then the other one is
    # picked ~1 s in; Settings stays open, in the new colours.
    shoot settings-switched -debugSampleHosts YES -debugSettings YES -debugSelectTheme "$( [[ $P == a ]] && echo b || echo a )"
    shoot settings-xl -debugSampleHosts YES -debugSettings YES "${XL[@]}"
    # iCloud sync (an in-memory store, never the real one): each status line, and the
    # Keychain switch's confirmation.
    for state in synced unavailable full off; do
        shoot "sync-$state" -debugSampleHosts YES -debugSettings YES -debugSync "$state"
    done
    shoot sync-keychain-ask -debugSampleHosts YES -debugSettings YES -debugSync synced -debugSyncAsk on

    # --- Files (SFTP browser), on the in-memory demo tree ---
    # Home folder (folders first, a link to a folder, sizes and dates), dotfiles shown,
    # a subfolder, the transfer tray (two running downloads, one done), the new folder
    # card, a folder delete confirmation, a refused folder's notice, largest text.
    shoot files -debugFiles YES
    shoot files-hidden -debugFiles YES -debugFilesHidden YES
    shoot files-sub -debugFiles YES -debugFilesPath /home/demo/projects
    shoot files-transfers -debugFiles YES -debugFilesPath /home/demo/backups -debugFilesTransfer YES
    shoot files-new-folder -debugFiles YES -debugFilesNewFolder YES
    shoot files-delete -debugFiles YES -debugFilesDelete photos
    shoot files-notice -debugFiles YES -debugFilesNotice YES
    shoot files-xl -debugFiles YES "${XL[@]}"
    # Files from a running session (the folder key in the session bar is pressed ~3 s
    # in): the demo tree at home, then at the folder an OSC 7 report would give.
    SETTLE=8 shoot session-files -demo YES -debugSessionFiles YES
    SETTLE=8 shoot session-files-osc7 -demo YES -debugSessionFiles 'file://demo.example.net/home/demo/projects'

    # --- Snippets (see Clack/Sources/Snippets/SnippetLaunchOptions.swift) ---
    # Empty first (no sample snippets yet): the session panel and the list.
    shoot snippets-picker-empty -demo YES -debugSampleSnippets NO -debugSnippetPicker YES
    shoot snippets-list-empty -debugSampleSnippets NO -debugSnippets YES
    # The session panel (sample snippets), searching it, landscape, largest text; one sent.
    shoot snippets-picker -demo YES -debugSnippetPicker YES
    shoot snippets-search -demo YES -debugSnippetSearch apt
    shoot snippets-picker-landscape -demo YES -debugOrientation landscape -debugSnippetPicker YES
    shoot snippets-picker-xl -demo YES -debugSnippetPicker YES "${XL[@]}"
    shoot snippets-sent -demo YES -debugSnippetSend 'disk space'
    # New snippet and the list, opened from the session's panel (no need to leave it).
    shoot snippets-picker-new -demo YES -debugSnippetPicker new
    shoot snippets-picker-manage -demo YES -debugSnippetPicker manage
    # The list (Hosts > More > Snippets), reordering, a delete, the editor and its problems.
    shoot snippets-list -debugSampleHosts YES -debugSnippets YES
    shoot snippets-reorder -debugSnippets YES -debugSnippetReorder YES
    shoot snippets-delete -debugSnippetDelete 'disk space'
    shoot snippets-editor -debugSnippetEditor 'update packages'
    shoot snippets-editor-new -debugSnippetEditor YES
    shoot snippets-editor-oversize -debugSnippetEditor YES -debugSnippetBody oversize
    shoot snippets-editor-empty -debugSnippetEditor YES -debugSnippetSave YES

    # --- Phase 2: terminal ---
    # Something on the clipboard so the paste key shows enabled.
    printf 'ls -la' | xcrun simctl pbcopy "$DEVICE"
    # The colour scheme: the demo's test screen with the keyboard down.
    shoot terminal-keyboard-down -demo YES -debugType 'size\n' -debugHideKeyboard YES
    shoot selection -demo YES -debugHideKeyboard YES -debugSelectAll YES
    # The phase-1 row (hide key in the row, 40 pt keys) next to the default (44 pt).
    shoot keys-classic -demo YES -debugKeyRow classic
    # Prediction indicator: off (setting Never), armed (nothing to predict: the demo
    # echoes at once), covering (predicted typing on screen over a slow link).
    shoot predict-off -demo YES -predictionMode never
    shoot predict-armed -demo YES -predictionMode adaptive
    # (covering: predict-portrait above.)
    # Pinch: text size changed to 18 pt the way a pinch does it, with the readout; the
    # demo's "size" then shows the transport got the new grid. Then predictions at a
    # pinched size and at a small one (align.py checks them).
    shoot pinch -demo YES -debugPinchTo 18 -debugPinchReadout YES -debugType 'size\n'
    shoot predict-pinched -demo YES -demoEchoDelay 30 -debugPinchTo 19 -debugType 'echo predicted text'
    shoot predict-small -demo YES -demoEchoDelay 30 -debugFontSize 10 -debugType 'echo predicted text'
    # Several lines pasted ask first; a tapped link asks with the whole URL.
    shoot paste-confirm -demo YES -debugPaste 'cd ~/src/clack\ngit pull --rebase\nmake test'
    shoot link-confirm -demo YES -debugLink 'https://github.com/migueldeicaza/SwiftTerm/issues?q=hyperlink'
done

xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true

# Predicted echo must line up with the real glyphs to the pixel, in both themes, at
# every size and orientation shot above.
for P in $PALETTES; do
    for f in predict-portrait predict-landscape predict-bigfont predict-pinched predict-small; do
        printf '%s  ' "$P-$f"; "$PYTHON" "$ROOT/tools/shots/align.py" "$OUT/$P-$f.png" | tail -1
    done
    printf '%s  ' "$P-predict-flagged"; "$PYTHON" "$ROOT/tools/shots/align.py" "$OUT/$P-predict-flagged.png" --flagged | tail -1
done

if [[ "$PALETTES" == "a b" ]]; then
    "$PYTHON" "$ROOT/tools/shots/compare.py" "$OUT" || echo "comparison sheets skipped (needs Pillow)" >&2
fi

# --- Sign-in: the server's own questions (keyboard-interactive) and RSA keys ---
# Appended block; re-arms the status bar the cleanup above cleared.
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
for P in $PALETTES; do
    shoot auth-questions -demo YES -demoAuth questions
    shoot auth-questions-rejected -demo YES -demoAuth questions-rejected
    shoot keys-rsa -debugSampleHosts YES -debugSampleKeys YES -debugKeys YES
    shoot key-detail-rsa -debugSampleHosts YES -debugSampleKeys YES -debugKeys YES -debugKeyDetail 'backup rsa 4096'
    shoot key-import-rsa -debugSampleHosts YES -debugKeyImport rsa
done
xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true

# --- App lock and the bell ---
# Appended block; re-arms the status bar the cleanup above cleared. The lock runs on a
# stand-in authenticator (-debugLock*: the simulator has no passcode), never saved.
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
for P in $PALETTES; do
    # Cold launch with App Lock on: the unlock is cancelled, so the Unlock key waits.
    shoot lock -debugLock YES
    # Over a session: the lock screen covers the terminal and its keyboard.
    shoot lock-session -debugLock YES -demo YES
    shoot lock-lockout -debugLock YES -debugLockResult lockout
    shoot lock-touchid -debugLock YES -debugLockDevice touchID
    # Settings: App lock off, on (unlocked first, so the grace keys show), no passcode.
    shoot settings-lock -debugSettings YES -debugSettingsSection lock
    shoot settings-lock-on -debugSettings YES -debugSettingsSection lock -debugLock YES -debugLockResult success
    shoot settings-lock-nopasscode -debugSettings YES -debugSettingsSection lock -debugLockDevice noPasscode
    # Settings: Bell, and the note when iOS has notifications off for Clack.
    shoot settings-bell -debugSettings YES -debugSettingsSection bell
    shoot settings-bell-denied -debugSettings YES -debugSettingsSection bell -debugBellPermission denied
done
# The permission question appears only when the switch is turned on (once per install,
# so it goes last and in one palette).
P=a shoot bell-permission -debugSettings YES -debugSettingsSection bell -debugBellNotify YES

# --- Open sessions: several at once, the session chip and menu, the hosts strip ---
# Saved sample hosts on the demo transport (-debugDemoHosts, no network), three open
# at once; nas asks a host key question while off screen (the chip's badge, the menu's
# "Needs you"). See Clack/Sources/OpenSessions/SessionLaunchOptions.swift.
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
OPEN3=(-debugSampleHosts YES -debugDemoHosts YES -debugOpenSessions 'build box,nas,pi' -debugAttention nas)
for P in $PALETTES; do
    # The session bar: chip (health, name, badge) left of the island, keys right.
    SETTLE=6 shoot sessions-bar "${OPEN3[@]}" -debugShowSession 'build box'
    SETTLE=6 shoot sessions-bar-landscape "${OPEN3[@]}" -debugShowSession 'build box' -debugOrientation landscape
    # The session menu: every open session, Hosts, Files, New session, End session.
    SETTLE=6 shoot sessions-menu "${OPEN3[@]}" -debugShowSession 'build box' -debugSessionMenu YES
    SETTLE=6 shoot sessions-menu-landscape "${OPEN3[@]}" -debugShowSession 'build box' -debugSessionMenu YES -debugOrientation landscape
    SETTLE=6 shoot sessions-menu-xl "${OPEN3[@]}" -debugShowSession 'build box' -debugSessionMenu YES "${XL[@]}"
    # Ending a live session asks first.
    SETTLE=6 shoot sessions-end-confirm "${OPEN3[@]}" -debugShowSession 'build box' -debugSessionMenu YES -debugEndSession YES
    # The hosts screen with sessions open: the strip (previews, status, X) and OPEN pills.
    SETTLE=7 shoot sessions-hosts "${OPEN3[@]}" -debugShowSession hosts
    SETTLE=7 shoot sessions-hosts-landscape "${OPEN3[@]}" -debugShowSession hosts -debugOrientation landscape
    SETTLE=7 shoot sessions-hosts-xl "${OPEN3[@]}" -debugShowSession hosts "${XL[@]}"
    # An SSH session closed when the background grace ran out, with Reconnect.
    SETTLE=7 shoot sessions-closed-background -debugSampleHosts YES -debugDemoHosts YES -debugOpenSessions 'nas' -debugGraceExpireAfter 4


# --- Jump hosts and port forwards (see Clack/Sources/Forwarding/ForwardingLaunchOptions.swift) ---
# The sample "grafana" host goes through "build box" and forwards port 3000. Its card
# ("via build box"), the editor's Connect through and Port forwards sections, the rule
# editor's panel is reached from there (not shot: no taps), a jump host's prompts with
# the hop named, the forwards panel live (made-up states) and not running, and the
# delete warning for a host that is another's jump host.
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
for P in $PALETTES; do
    shoot hosts-jump -debugSampleHosts YES
    shoot editor-route -debugSampleHosts YES -debugEditor grafana -debugEditorScroll route
    shoot editor-forwards -debugSampleHosts YES -debugEditor grafana -debugEditorScroll forwards
    shoot editor-forwards-mosh -debugSampleHosts YES -debugEditor 'build box' -debugEditorScroll forwards
    shoot jump-hostkey -debugSampleHosts YES -debugJumpPrompt hostkey
    shoot jump-password -debugSampleHosts YES -debugJumpPrompt password
    shoot forwards-live -debugSampleHosts YES -debugForwards grafana -debugForwardsDemo YES
    shoot forwards-idle -debugSampleHosts YES -debugForwards grafana
    shoot hosts-delete-jump -debugSampleHosts YES -debugDeleteHost 'build box'
done
xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true

    # --- Many hosts: import from SSH config, search, groups (Clack/Sources/Hosts/HostsLaunchOptions.swift) ---
    # Every shot starts from a known list (-debugFreshHosts): the sample hosts for the
    # import (nas is the duplicate, "laptop ed25519" the matched key), or the grouped
    # example set (twelve hosts, "work" and "homelab"). -debugCollapseGroups resets the
    # per-device collapse state each time ("-" names no group).
    xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
    SAMPLE=(-debugFreshHosts YES -debugSampleHosts YES -debugSampleKeys YES)
    GROUPED=(-debugFreshHosts YES -debugGroupedHosts YES)
    # The paste step with the example config, its preview (Include and Match skipped, a
    # jump host, forwards, the duplicate further down), and a host with no User.
    shoot import-paste "${SAMPLE[@]}" -debugImport sample
    shoot import-preview "${SAMPLE[@]}" -debugImport preview
    shoot import-preview-xl "${SAMPLE[@]}" -debugImport preview "${XL[@]}"
    shoot import-user "${SAMPLE[@]}" -debugImport user
    # Imported: the hosts screen offers Undo import.
    shoot hosts-import-undo "${SAMPLE[@]}" -debugImportUndo YES
    # Groups expanded, collapsed, searching, at the largest text size, with sessions open.
    shoot hosts-groups "${GROUPED[@]}" -debugCollapseGroups -
    shoot hosts-groups-collapsed "${GROUPED[@]}" -debugCollapseGroups work,homelab
    shoot hosts-search "${GROUPED[@]}" -debugCollapseGroups - -debugHostSearch deploy
    shoot hosts-groups-xl "${GROUPED[@]}" -debugCollapseGroups work "${XL[@]}"
    SETTLE=7 shoot hosts-groups-sessions "${GROUPED[@]}" -debugCollapseGroups - -debugDemoHosts YES -debugOpenSessions 'build box,nas' -debugShowSession hosts
    SETTLE=7 shoot hosts-groups-sessions-xl "${GROUPED[@]}" -debugCollapseGroups - -debugDemoHosts YES -debugOpenSessions 'build box,nas' -debugShowSession hosts "${XL[@]}"
    # The editor's Group row, and renaming a group from its header.
    shoot editor-group "${GROUPED[@]}" -debugEditor db -debugEditorScroll group
    shoot group-rename "${GROUPED[@]}" -debugGroupName work
    xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true


    # --- Agent forwarding (see Clack/Sources/Agent/AgentLaunchOptions.swift) ---
    # The editor's Forward agent row off, on (ask, the sign-in key offered), its Keys
    # offered panel, and on a mosh host (the note); on the demo transport, a session
    # forwarding with the Allow card up, and the Sessions menu's key glyph.
    xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
    shoot editor-agent-off -debugSampleHosts YES -debugSampleKeys YES -debugEditor nas -debugEditorScroll agent
    shoot editor-agent -debugSampleHosts YES -debugSampleKeys YES -debugSeedAgent pi -debugEditor pi -debugEditorScroll agent
    shoot editor-agent-keys -debugSampleHosts YES -debugSampleKeys YES -debugSeedAgent pi -debugEditor pi -debugEditorScroll agent -debugAgentKeyPicker YES
    shoot editor-agent-mosh -debugSampleHosts YES -debugSampleKeys YES -debugEditor 'build box' -debugEditorScroll agent
    SETTLE=6 shoot agent-card -debugSampleHosts YES -debugDemoHosts YES -debugOpenSessions pi -debugShowSession pi -debugAgentDemo ask
    SETTLE=6 shoot agent-sessions-menu -debugSampleHosts YES -debugDemoHosts YES -debugOpenSessions 'pi,nas' -debugShowSession pi -debugAgentDemo YES -debugSessionMenu YES
    xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true



# --- Find, links, remote copy (see Clack/Sources/Find/FindLaunchOptions.swift) ---
# The demo's scrollback/links/osc52 commands (no network). Find from the session menu:
# matches highlighted mid-scrollback, keyboard down with a regex, landscape, largest
# text. The link card: a wrapped address, an OSC 8 link (its real target), copy only
# (ssh). Remote copy: the Ask toast, Always, over the limit. The menu's Find, Settings.
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
SETTLE=9 shoot find-scrollback -demo YES -debugType 'scrollback 3000\n' -debugFind error -debugFindStep 25
SETTLE=14 shoot find-keyboard-down -demo YES -debugType 'scrollback 3000\n' -debugFind 'retry_1[0-2]' -debugFindRegex YES -debugFindStep 40 -debugFindKeyboardDown YES
SETTLE=9 shoot find-landscape -demo YES -debugOrientation landscape -debugType 'scrollback 3000\n' -debugFind warning -debugFindStep 30
SETTLE=9 shoot find-xl -demo YES -debugType 'scrollback 3000\n' -debugFind 'module-1' -debugFindStep 5 "${XL[@]}"
SETTLE=7 shoot link-wrapped -demo YES -debugType 'links\n' -debugTapText 'wraps/across' -debugTapTextAfter 4
SETTLE=7 shoot link-osc8 -demo YES -debugType 'links\n' -debugLink 'https://login.example.net/account/verify' -debugLinkFromProgram YES
SETTLE=7 shoot link-copy-only -demo YES -debugType 'links\n' -debugTapText 'deploy@build' -debugTapTextAfter 4
SETTLE=6 shoot remote-copy-ask -demo YES -remoteCopy ask -debugType 'osc52\n'
SETTLE=4.6 shoot remote-copy-always -demo YES -remoteCopy always -debugType 'osc52\n'
SETTLE=6 shoot remote-copy-too-large -demo YES -remoteCopy ask -debugType 'osc52 big\n'
SETTLE=6 shoot sessions-menu-find -demo YES -debugSessionMenu YES
shoot settings-remote-copy -debugSettings YES -debugSettingsSection remoteCopy
xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true
done
xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
xcrun simctl status_bar "$DEVICE" clear >/dev/null 2>&1 || true
