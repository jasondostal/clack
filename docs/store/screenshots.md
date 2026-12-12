# Screenshots

## The set (screenshots/iphone-6.9/)

Raw simulator captures, 1320 x 2868 portrait PNG, no frames or captions, status bar
fixed at 9:41 / full battery. Made by `tools/shots/store.sh` on an iPhone 18 Pro Max
simulator (iOS 27.2) from a Debug build (the shots are driven by debug launch
arguments; the script resets the simulator keychain first so no keys from earlier
debug runs appear). Only sample data: example.net / .local / 10.0.0.1 hosts, the demo session,
the in-memory demo file tree, placeholder keys.

| # | File | Shows |
|---|---|---|
| 1 | 01-terminal.png | A session: `ls -la` in colour, keyboard up with the keycap row |
| 2 | 02-predictive-echo.png | Predictive echo: typed text shown (underlined) before the slow server answers, bolt filled |
| 3 | 03-sessions.png | Hosts with three sessions open: the strip with live previews, OPEN and NEEDS YOU pills, a host reached "via build box" |
| 4 | 04-session-menu.png | The session menu: switch sessions, Find, Files, New session, End session |
| 5 | 05-find.png | Find in the scrollback: "36 of 61", the current match highlighted |
| 6 | 06-files.png | Files: the SFTP browser (folder search, folders, a link, sizes, permissions) |
| 7 | 07-snippets.png | The snippets panel over a session |
| 8 | 08-host-key.png | A new server's key to check: fingerprint, Cancel / Trust and connect |
| 9 | 09-keys.png | Keys: an RSA and two Ed25519 keys, and which hosts use them |
| 10 | 10-themes.png | Settings in the Slate theme: themes, text size, key row, predictive echo |

App Store Connect takes up to ten per size; this is all ten, in the suggested order.

Regenerate:

    DEVICE=<udid of a booted iPhone 18 Pro Max simulator> \
    APP=<DerivedData>/Build/Products/Debug-iphonesimulator/Clack.app \
    tools/shots/store.sh            # writes docs/store/screenshots/iphone-6.9

## Not in the set, and why

- **Secure Enclave key**: on the Simulator a debug build uses a labelled software
  stand-in ("Enclave (simulated)"), so this shot has to be taken on a real iPhone
  (Keys > New > Secure Enclave, then the key's panel). TODO-OWNER if wanted.
- **Resume after the app was closed**: needs a real mosh server; shoot on device if
  wanted (the "suspended session" card on Hosts).

## Sizes App Store Connect asks for (unverified here)

From Apple's published screenshot specifications as known before this was written (not
verifiable from Xcode): for iPhone, a **6.9-inch** set (1320 x 2868, 1290 x 2796 or
1260 x 2736 portrait) is required and is scaled down for smaller iPhones; a 6.5-inch
set is only needed if no 6.9-inch set is given. The app is iPhone-only
(TARGETED_DEVICE_FAMILY 1), so **no iPad screenshots** are required. Check the current
requirements on the version page in App Store Connect before uploading.

The captures measure 1320 x 2868, which matches the first 6.9-inch size above. Total
size of the set: about 3.1 MB, each file under 0.5 MB.
