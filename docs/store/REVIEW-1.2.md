# Clack 1.2 (6) review

Clack 1.2 adds experimental [Rex](../rex.md) support alongside SSH and Mosh. On a saved host, you can open a different protocol for one connection and keep the original default. In a Rex terminal, you can switch sessions without having to detach.

## Product decisions

| Situation | What changed |
|---|---|
| Going back to Hosts and reconnecting returns to the same pane | Tap **Rex panes** beside the terminal name, or **Panes** on a smaller phone. The list marks the current pane. Choosing an open pane returns to its tab. The host’s menu also offers **Rex panes** while a Rex tab is open. The terminal’s back arrow still goes to Hosts. |
| A host usually opens in Mosh | **Open with** offers the other protocols for one connection. The host keeps its default. New one-off connections omit startup commands, agent forwarding and port forwards. Login identity and connection settings matter when reusing a tab. |
| Several panes are called “shell” | The picker emphasizes names, programs and folders. Status can flag a prompt or show progress. A short ID distinguishes ambiguous rows. Search and a separate group for empty sessions keep long lists usable. |
| A program is waiting in another tab | Clack follows Rex program status events. The badge counts waiting tabs and the switcher distinguishes approval, questions and sign-in. On long lists the raised hand filters waiting panes. The user answers in that terminal. |
| A desktop is still using a pane | The eye opens a read-only text preview. **Take over** requires confirmation. A fresh ownership request on a previously free pane fails if another client got there first. |
| An editor needs to stay open | **Detach** leaves the server process alone. The saved host can return to its last free pane. Two opaque IDs are kept locally. A stale or busy shortcut returns to the picker. |
| A command needs editing | **Compose** edits locally for all three protocols. A one-line insert omits Return. A multiline paste can be reviewed, edited or trimmed. After a Rex disconnect, retry can return an unsent draft to the same pane. |
| A shell has changed directories | Files asks Rex for the current program’s directory in parallel with SFTP login. It can fall back to an OSC 7 report or the home directory. |
| SSH worked but the Rex service didn’t answer | **Open SSH shell** offers another tab. The original tab can retry. A host key or sign-in error keeps its own message. |

## What testing changed

- A scripted reporter on a real server exposed two event types. Removing a request emits a different event from changing it. Clack handles both, groups bursts and checks which tasks remain. A test sent 64 progress updates beside an approval request. Clearing the request revealed 63% progress in two clients. Another test kept sibling panes separate. The UI test verified the badge, filter, prompt and return to progress without a model or an agent account.
- Switching back to an earlier Rex tab now updates the saved return destination without changing the host’s login timestamp. The live UI run checked a cold return to that tab after the more recent connection.
- A full-screen program reopened one row too low. The snapshot bridge now homes the alternate buffer after switching, preserves the shell underneath and restores the cursor and scrolling region. A Vim buffer with an unsaved thirteenth line survived detaching and a cold launch. The terminal pixels matched. The separate background return matched the entire prior PNG byte for byte.
- A fast detach could leave a final Return queued. Deliberate detach now drains accepted input. An interrupted connection never replays an uncertain write. Ten live burst runs delivered 24,000 numbered lines apiece in order, including final output before exit.
- The previous [termination warning](REVIEW-1.1.md#limits) exposed a shared deadline for Mosh sessions. Each live transport now starts freezing independently at foreground priority. Tied timestamps preserve tab order. Both saved shells returned with their original process IDs after a simulated quit and a subsequent cold restart. UIKit may terminate the app without delivering this callback. Background suspension remains a separate path.
- The smallest phone needed a shorter landscape layout. The preview action, keyboard and draft controls were checked on an iPhone 13 mini simulator, including the largest accessibility text setting.

## Verification

These are distinct passing methods for build 6. Each method counts once across all runs.

| Suite | Passed | Coverage |
|---|---:|---|
| App | 611 | Session reuse, draft recovery, storage, credentials, host migration, sync rules, Files and UI models |
| UI | 9 | Eight normal journeys and a separate opt-in run against an isolated Rex server |
| Core | 413 | 171 SSH, 151 Mosh, 47 SFTP, 21 transport and 23 Rex |
| **Total** | **1,033** | Every environment-dependent skip passed in a separate configured run |

The local core run passed 346 methods and skipped 67 that needed other services. The extra runs used OpenSSH, SFTP, a loopback keyboard-interactive rejection fixture, Mosh under simulated loss and latency, and Rex 1.0.1 on Linux. The display tests compared a local Mosh server with terminal recordings from Linux applications over SSH. Those tests allow specific differences in terminal attributes and alternate-screen behavior.

The iPhone 17 Pro Max simulator ran the app suite and eight standard UI journeys. On an iPhone 13 mini simulator, the [live Rex test](../rex.md#tests) used **Open with → Rex** on a Mosh profile. It checked portrait and landscape, the host menu, the current pane checkmark, switching across two Rex sessions, returning by pane ID without a duplicate tab, an approval prompt, a cold return and the picker after detaching. Both ran iOS 27.2.

The release archive passed strict code-signature verification. Its arm64 UUID matches the debug symbols. The Clack executable and Swift compatibility library matched build 5 byte for byte up to their code signatures. The two Info.plist files differed only in their build number. The iPhone deployment target remains iOS 17.

### Earlier 1.2 checks

Build 5 also passed the live flow on an iPhone 17 Pro simulator with a saved Rex profile. During development the three Mosh shutdown and ordering tests each passed ten iterations without the earlier priority warning. Other checks covered the following cases.

- Installed the Release simulator build over a 1.1 (2) Debug build with a live Mosh shell. Its delayed command printed the same PID after the upgrade. The two saved profiles matched. Launching 1.1 with a new Rex profile in the file still showed both older hosts. A write by the older app can discard fields it doesn’t understand. Use **Open with** when switching versions.
- Exercised two competing Rex clients, cancel and explicit takeover, a dropped connection during Compose, a busy retry, preview of long output, empty sessions, terminal switching and an SFTP directory containing a space. Sync tests used separate in-memory devices.
- Built with Xcode 27.2 for the iPhone 13 mini, iPhone 17 Pro and iPhone 18 Pro Max simulators on iOS 27.2. Verified the local arm64 iOS archive’s Apple Development signature, version, bundled licenses and privacy manifest. The deployment target remains iOS 17. The [store set](screenshots.md) uses sample data.

## Phone checks

An iPhone running build 3 returned to the original Rex shell and resumed a Mosh session opened ten days earlier. The release build was verified separately in the simulator and by archive comparison.

For further device testing, leave a Mosh tab open, choose **Open with → Rex** on that host and preview a pane also open on a desktop. Check that the desktop stays the same size. Switch networks, return to the original Mosh tab and try a Rex reconnect with text still in Compose. Check the unsent draft and both original shells.

Other device checks include Face ID and Secure Enclave signing, app lock on return, key haptics, hardware keyboard behavior and two-device iCloud sync. Test an older supported iOS release if available. Simulator results don’t establish these behaviors on a phone.

## Release boundary

Keep the experimental label. The client uses Rex API revision 31, an internal SSH bridge and a pinned snapshot decoder. An incompatible server can require a client update. One tab shows one terminal pane. Live activity requires a program that reports its own status. Clack has no remote-control interface for agents and sends no background notifications for these reports. Graphics, arbitrary block layouts and full restoration of every terminal mode remain outside 1.2. Apple accepted build 6 for review on December 15, 2026, with automatic release after approval.
