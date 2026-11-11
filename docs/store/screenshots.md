# Screenshots

## The set (screenshots/iphone-6.9/)

Raw simulator captures, 1320 x 2868 portrait PNG, no frames or captions, status bar
fixed at 9:41 / full battery. Made by `tools/shots/store.sh` on an iPhone 18 Pro Max
simulator (iOS 27.2) from a Debug build (the shots are driven by debug launch
arguments). Only sample data: example.net / .local / 10.0.0.1 hosts, the demo session,
the in-memory demo file tree, placeholder keys.

| # | File | Shows |
|---|---|---|
| 1 | 01-hosts.png | Hosts as cards: mosh and SSH, a startup command, last connected, quick connect bar |
| 2 | 02-terminal.png | A session: `ls -la` in colour, keyboard up with the keycap row |
| 3 | 03-predictive-echo.png | Predictive echo: typed text shown (underlined) before the slow server answers, bolt filled |
| 4 | 04-files.png | Files: the SFTP browser (folders, a link, sizes, permissions) |
| 5 | 05-snippets.png | The snippets panel over a session |
| 6 | 06-keys.png | Keys: imported keys and which hosts use them |
| 7 | 07-link-stalled.png | The link drops: the session stays, "No contact for 11 s" |
| 8 | 08-themes.png | Settings in the Slate theme: themes, text size, key row, predictive echo |

Suggested order in App Store Connect: 2, 3, 1, 4, 7, 5, 6, 8 (the terminal first).

Regenerate:

    DEVICE=<udid of a booted iPhone 18 Pro Max simulator> \
    APP=<DerivedData>/Build/Products/Debug-iphonesimulator/Clack.app \
    tools/shots/store.sh            # writes docs/store/screenshots/iphone-6.9

## Not in the set, and why

- **Host key card** (`-demo YES -demoHostKey new`): the "Cancel" button renders as an
  empty narrow pill next to "Trust and connect" (seen on iOS 27.2 simulator). It is a
  real layout bug, not a screenshot artefact; see the lane report. Swap it in for shot 7
  once fixed: it sells the security story better.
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
size of the set: about 2.3 MB, each file under 0.5 MB.
