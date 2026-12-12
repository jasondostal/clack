# Clack 1.1 (2) review

The review started from 1.0 on an iPhone 17e simulator. The release checks used iOS 27.2 on that device and an iPhone 18 Pro Max simulator. [Store screenshots](screenshots.md) use the offline demo and sample hosts.

## Changes by task

| Task | Problem found in 1.0 | Result in 1.1 |
|---|---|---|
| Start or return to a session | The camera cutout squeezed four actions together. Returning to Hosts in portrait took a trip through the session menu. | Hosts and Files have direct controls. The bar uses about three extra terminal rows on the smaller phone. Files stays in the menu when space runs short. |
| Find a host | Repeated dividers and labels took up space. Search appeared only after seven hosts. | Quieter cards, separate action menus, a Settings shortcut and search from the second host. Large text puts badges below titles. |
| Create a host | Group and jump settings came before authentication. Closing the editor lost work. | Address, transport and sign-in come first. Configured options stay expanded. Cancel offers to keep editing or discard changes. |
| Connect once | Key import required leaving the panel. Reuse could ignore a different protocol, username case or key. | Inline import and separate session matching for distinct logins. The editor and Quick connect share command parsing. |
| Manage passwords | A blank field could mean two things. A failed profile write could leave changed credentials behind. | Explicitly keep, replace or forget a password. Local write failures roll back host and snippet edits. |
| Work with files | No folder search. A failed replacement could erase the previous file. | Search respects hidden files and clears on folder changes. A replacement uploads to a sibling file before rename. Unconfirmed new uploads use exclusive creation. |
| Edit snippets | Cancel discarded edits. The Return switch could imply that multiline text never executes. | Explicit discard choice and a warning about earlier lines. |

## Verification

- 585 app tests and four UI journeys passed. The UI tests interact with the host editor, Quick connect and import, Find, and Files through a live demo session. The simulator tests use a steady cursor to avoid waiting for the blinking cursor to finish animating.
- The Swift package ran 390 tests with 331 passes and 59 environment-dependent skips. A separate loopback run passed 25 integration tests against OpenSSH, SFTP and mosh-server, including exclusive create, replacement, transfer cancellation, resizing, a socket change, heartbeat and session recovery.
- Visual checks covered both themes, accessibility text, landscape, empty and grouped lists, saved and open sessions, import, key warnings, Files, search, snippets and settings. Existing tests also exercise host-key trust, agent prompts, forwarding, sync, app lock, link and clipboard handling, and notifications.

## Limits

- A replacement needs a server that can rename over a file. Clack declines to replace links or folders. Ordinary permission bits are copied. The new file may have different ownership, ACLs or extended attributes. A connection loss can leave a temporary file on the server.
- The termination test passed with a thread-priority warning. The synchronous final save waits up to two seconds at process termination. Background suspension has its own asynchronous path.
- Physical-device checks remain for Wi-Fi to cellular handoff, Secure Enclave and Face ID, haptics, and cross-device iCloud sync. The live integration run used local processes. It did not cover every remote Linux fixture.
