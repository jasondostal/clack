# Clack 1.2 screenshots

## Order submitted with 1.2 (6)

The first three screens show the terminal, typing and open sessions. The Rex picker sits beside the session switcher so you can see the difference between a pane on the server and a tab on the phone. The host key prompt is a spare.

| Position | Capture | What to look for |
|---|---|---|
| 1 | [Terminal](screenshots/iphone-6.9/01-terminal.png) | A shell, directory listing and the key row |
| 2 | [Predictive echo](screenshots/iphone-6.9/02-predictive-echo.png) | Pending typing underlined, bolt lit |
| 3 | [Open sessions](screenshots/iphone-6.9/03-sessions.png) | Live previews and a host waiting for approval |
| 4 | [Rex](screenshots/alternates/rex-sessions.png) | Two projects, a running build, a deploy waiting for input and read-only preview controls |
| 5 | [Switcher](screenshots/iphone-6.9/04-session-menu.png) | Protocol badges, Compose, Find and Files |
| 6 | [Files](screenshots/iphone-6.9/06-files.png) | Folder search and a directory listing |
| 7 | [Find](screenshots/iphone-6.9/05-find.png) | The selected match in a build log |
| 8 | [Snippets](screenshots/iphone-6.9/07-snippets.png) | Saved commands over the shell |
| 9 | [Keys](screenshots/iphone-6.9/09-keys.png) | Sample software keys and the hosts that use them |
| 10 | [Slate](screenshots/iphone-6.9/10-themes.png) | Alternate theme and keyboard settings |
| Spare | [Host key](screenshots/iphone-6.9/08-host-key.png) | Fingerprint review before trusting a new host |

## Capture notes

These are 1320 × 2868 portrait RGB PNGs from an iPhone 18 Pro Max simulator running iOS 27.2. Apple accepts [up to ten images per size and this resolution for the 6.9-inch iPhone set](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications). Clack targets iPhone only.

The numbered source files keep the original names so the offline script can regenerate the complete demo set. Use a **disposable** booted simulator. The script uninstalls Clack and resets that simulator’s Keychain. It disables sync, opens sample hosts, the offline demo, the in-memory file tree and placeholder keys. It sets the status bar to 9:41 and clears the override at the end.

```sh
DEVICE="<disposable simulator UDID>" \
APP="DerivedData-sim/Build/Products/Debug-iphonesimulator/Clack.app" \
tools/shots/store.sh
```

The Rex image is separate. It came from a running, isolated Rex 1.0.1 server filled with sample data. To refresh it, use a test host named **Studio**. Create sessions **Clack** and **Website**. Name the first three windows Editor, Tests and Build log. Name the remaining two Preview and Deploy. Run a terminal editor, report progress and a request for input through [Rex program status](https://www.superlogical.com/rex/docs/build/program-status), then open the directory before entering a pane. Check all visible names, paths and labels before capture. Keep personal servers and private terminal output out of this set.

```sh
file=docs/store/screenshots/alternates/rex-sessions.png
xcrun simctl io "$DEVICE" screenshot --type=png "$file"
swift tools/shots/store-png.swift "$file"
```

The exporter checks the dimensions, alpha channel and decoded pixels before replacing each PNG. Leave Secure Enclave demonstrations to a physical iPhone.
