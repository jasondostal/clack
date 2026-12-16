# App Privacy ("nutrition label") and the privacy manifest

## Changes in 1.2

Clack opens the Rex control and terminal streams inside the user's SSH connection. The server the user selects supplies pane names, status reports, working directories and previews. Clack displays requests for input locally. It uses no push service for those reports.

For a saved host, Clack can keep the last connection time and the two identifiers for the last Rex pane in a device-local activity file. The file is separate from host sync. It contains no pane names, terminal output, status reports, drafts or access tickets. Compose holds its unsent text in memory. The privacy manifest in build 6 matches the one in build 5.

## Answer in App Store Connect

**Data Not Collected.** ("Do you or your third-party partners collect data from this
app?" -> No.)

Apple's definition: data is "collected" when it is transmitted off the device in a way
that the developer or a third-party partner can access it beyond what is needed to
service the request in real time. Checked against the code on 2026-11-11:

| What leaves the device | Where it goes | Collected by the developer? |
|---|---|---|
| Terminal input/output, SFTP file contents, sign-in passwords, key signatures | Only the server the user chose to connect to (SSH/mosh/SFTP) | No: the developer runs no server; the traffic goes to the user's own host. |
| Hosts, settings, known host keys, snippets | The user's own iCloud account, via `NSUbiquitousKeyValueStore` (Clack/Sources/Sync) | No: iCloud key-value storage is private to the user's Apple ID; the developer has no access. |
| Keys and saved passwords, only if the user turns on Sync keys and passwords | The user's iCloud Keychain (`kSecAttrSynchronizable`, Clack/Sources/Credentials) | No: end-to-end encrypted by Apple; the developer has no access. Off by default. |
| Secure Enclave keys | Nowhere: created in the Secure Enclave, stored this-device-only, never synced | No |
| Suspended mosh session state (for resume) | The device's own Keychain (Clack/Sources/Resume/ResumeStorage.swift) | No |
| Bell notifications (host name, the terminal's title) | Nowhere: local notifications, made and shown on the device (`UNUserNotificationCenter`, Clack/Sources/Notifications); no push, no APNs registration | No |
| App Lock (Face ID / Touch ID / passcode) | Nowhere: `LocalAuthentication` answers yes or no on the device; Clack never sees biometric data | No |

Verified by grep: no `URLSession` and no HTTP(S) endpoint in Clack/Sources or
ClackCore/Sources (the only URLs are the acknowledgements' project links, shown as text);
no analytics, crash-reporting or advertising SDK in Package.resolved; no IDFA/ATT use.
Network traffic is SSH (TCP) and mosh (UDP) to user-entered hosts only.

If the owner later adds crash reporting, analytics, a support form or a server of any
kind, this answer has to be revisited.

## Privacy manifest (Clack/Resources/PrivacyInfo.xcprivacy)

- `NSPrivacyTracking` false, no tracking domains, no collected data types.
- Required-reason APIs, found by grepping our sources and every package linked into the
  app binary (the linked set was read from the build products: SwiftTerm, NIO*, NIOSSH,
  Crypto, Atomics, DequeModule/InternalCollectionsUtilities/SpanPreview):

| Category | Reason | Where |
|---|---|---|
| UserDefaults | CA92.1 (this app's own defaults) | AppSettings, `@AppStorage`, LaunchOptions, sync bookkeeping |
| System boot time | 35F9.1 (time between events in the app) | `ProcessInfo.systemUptime`, TerminalSession's clock |
| File timestamp | C617.1 (files in the app container) | SwiftTerm `fstat` (KittyGraphics file reads); demo file tree's upload reads a local file's size |
| File timestamp | 3B52.1 (files the user picked) | Files browser and SFTP upload: `FileManager.attributesOfItem` for the size of a file picked in the document picker |

- Not used anywhere in the app binary: disk space APIs, active keyboard APIs.
- Packages that ship their own manifest (bundled as `swift-nio_NIOPosix.bundle` and
  `swift-crypto_Crypto.bundle` in the app): NIOPosix declares File timestamp 0A2A.1;
  swift-crypto declares nothing. SwiftTerm, swift-nio-ssh, swift-atomics and
  swift-collections ship none; their uses are covered by the app's manifest above.
- NSUbiquitousKeyValueStore and the Keychain are not required-reason APIs.
