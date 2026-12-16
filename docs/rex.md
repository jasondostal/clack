# Rex in Clack

Rex is experimental in Clack 1.2. The [Rex server](https://www.superlogical.com/rex/docs/what-is-rex) owns the terminal. You can leave an editor open, disconnect your phone and return to the same process later. Each tab in Clack shows one terminal pane.

| What you want | Choose | The host needs |
|---|---|---|
| A shell for this connection | SSH | An SSH login |
| To keep typing as your phone changes networks | Mosh | SSH, `mosh-server` and a reachable UDP port |
| To open a specific pane that keeps running on the server | Rex | SSH and a running Rex server for that account |

## Connect

1. Install Rex on the host as the user you sign in as. A noninteractive SSH login must find `rex` on PATH or at `~/.local/bin/rex`. Run `rex server start` there. You can create your first session from Clack.
2. On a saved host, open **More → Open with → Rex**. The saved default stays the same. You can also choose **Rex** in **Add host** or **Quick connect**. Use your normal SSH port, credentials and jump route. Check the host key as usual.
3. Tap the eye to see recent output. Tap the row to open the pane at your phone’s size. **New Rex session** starts a shell. The plus beside a session starts a window in that session. Leave either name blank to let Rex choose.

If SSH works but the Rex service does not answer, **Open SSH shell** opens a separate plain shell when there’s a free tab. Check `rex server status` and start the server if needed. Switch back to the Rex tab and tap **Reconnect**. Clack never installs or starts the server.

## Find the right pane

While connected, tap **Rex panes** beside the session name. On smaller phones the key says **Panes**. The list marks your **Current pane**. Tap the back arrow in the list to return to it, or open a different pane in another tab. Your original terminal stays connected.

The back arrow in the terminal goes to **Hosts**. While a Rex tab for that host is open, choose **More → Rex panes** to see the list again. This works even if the host normally opens in Mosh or SSH. Opening the same login with Rex again takes you back to an existing tab.

- Clack groups panes by session. A pane name takes priority over the window name. When Rex supplies the information, you’ll see the foreground program and the last part of its working directory. Short IDs distinguish otherwise identical rows.
- On longer lists, search by session, window, pane, program, folder, reported status or ID. When a program is waiting, the raised hand beside Refresh shows how many panes need you. Tap the hand to filter the list. Tap it again to show all panes. Sessions with no terminal panes are grouped below live ones. You can add a window to one without recreating it.
- Program status updates live. Pull down or tap Refresh to pick up new panes, names, folders and changes of ownership.
- **Preview** reads a plain-text snapshot of recent output, up to 60 lines from the last 8 KiB. You can refresh or select text. Preview leaves the pane’s size and owner alone.
- **Open in Clack** takes you back to the tab you already have. **In use** means another client controls the pane’s size. **Take over** changes its size for everyone. Other clients might still see or type into it. Clack disconnects if it loses ownership.

## When a program needs you

A coding agent, build or other program can [report its state to Rex](https://www.superlogical.com/rex/docs/build/program-status). Leave that Rex tab connected and switch to another Clack tab, including SSH or Mosh. If the program is waiting for you, a badge appears on the session name. Tap it to see which pane needs approval, has a question or needs sign-in. Open the pane to inspect the prompt and answer there. Switching tabs never approves anything.

In the pane list and switcher, a request for input takes priority over an error, work in progress or a finished task. If a request clears while a second job is running, the progress comes back. Clack uses the program’s reports and doesn’t try to detect prompts from screen text. An agent that sends no reports can still run in the terminal. These indicators are in-app only. After a detach you’ll get the current state on your next connection.

Rex’s optional [agent skill](https://www.superlogical.com/rex/docs/automate/agent-skill) teaches agents how to use the Rex CLI on the host. Clack doesn’t install the skill, grant remote control of the phone or act on the program’s behalf. SSH agent forwarding is a separate feature for keys.

To try the indicator without an agent, run this one line in a spare Rex shell using Bash. Switch tabs, then come back and press Return. It clears its own report.

```sh
(printf '\033]7501;state=blocked:kind=question:app=example:id=clack-demo\033\\'; printf 'Press Return to continue. '; IFS= read -r answer; printf '\033]7501;state=clear:id=clack-demo\033\\')
```

## Work in a terminal

Tap the session name to switch tabs, or swipe along the session bar. The session menu also offers **Rex panes**. Browsing uses a fresh login and temporarily needs a free tab. At the eight-tab limit, the shortcut opens the session menu so you can switch tabs or detach. **Rename pane** changes its name on the server for everyone. **Files** opens a separate SFTP connection and asks Rex for the active program’s folder. If unavailable, Clack can use the shell’s OSC 7 report or your home directory.

**Compose** works with SSH, Mosh and Rex. Edit a command or prompt on the phone. **Insert** types a single line without pressing Return. If the text contains a line break, **Review** shows what you’re about to paste. A shell can run pasted lines immediately. **Edit paste** and **Remove trailing Return** let you fix a paste first.

If the Rex connection drops while you’re editing, **Reconnect with draft** retries only the same free pane. Clack returns you to the editor without sending the draft. If someone else has the pane, you can copy your text or retry later. Drafts live in memory. Closing the tab or quitting the app can lose them.

## Leave and return

- **Detach** closes the tab and leaves the shell running. After you detach the last Rex tab for that login, opening Rex normally shows the picker. Typing `exit` in the shell ends that shell. Closing a tab never asks Rex to delete a session.
- When the iOS background grace period expires, Clack detaches. **Reconnect** tries the same session and pane IDs. A missing or busy pane brings up the list.
- After quitting Clack, a normal login opens the list. For a saved host, **More → Return to last pane** goes straight to the last pane you viewed on that host if it’s still free. On a host saved for SSH or Mosh, the action is called **Return to last Rex pane**. Opening SSH or Mosh leaves that shortcut intact.
- The shortcut stores two opaque IDs in the device’s file-protected host activity record. Pane names, working directories, previews, drafts and tickets stay out of that record and iCloud sync. The saved host profile itself follows your usual sync setting.

## Implementation and limits

Clack speaks Rex API revision 31, tested with Rex 1.0.1 on Linux. Its SSH bridge uses `rex --autostart=false __internal dial-stdio`, an internal Rex command that may change. There’s no extra listening TCP port. SwiftNIO upgrades two SSH exec channels on one login to WebSockets. The control channel handles the directory, ownership, UTF-8 input and resizing. A single-use ticket opens the selected terminal’s data channel.

The data stream starts with a binary [Ghostty snapshot](https://lib.ghostty.org/vt/guide-snapshots.html). Clack uses the pinned libghostty-vt 1.1.0 framework to decode the screens and pending parser bytes. SwiftTerm renders the restored state and subsequent terminal output. Unknown snapshot versions and snapshots or restored screens over 32 MiB fail the connection. A receive queue that fills up reports an error so you can reconnect to a fresh screen. Clack never replays unacknowledged input.

Clack supports terminal panes in Rex windows. Graphics, arbitrary split layouts, other block types and exact restoration of every terminal mode remain outside this release. Rex ignores startup commands, port forwards and agent forwarding. Clack keeps those settings on a saved profile. **Open with** uses the saved login and jump route for another protocol, without applying startup commands, forwarding rules or agent forwarding. If the matching connection is already open, Clack returns to it.

Older Clack builds can’t read Rex profiles. If you use several app versions, try **Open with** from an SSH or Mosh profile first.

## Tests

Run the offline tests on a Mac. The live tests skip unless you supply the disposable fixture.

```sh
(cd ClackCore && swift test --filter ClackRexTests)
```

For a live run, use a trusted, noninteractive SSH login to a **test host** with Rex installed, a POSIX shell, `seq`, `awk`, `stty` and fractional `sleep`. The script starts a separate Rex instance on a private Unix socket with a temporary state directory. It creates a loopback-only SSH relay and a temporary key on the Mac. The normal Rex server and its panes are left alone.

```sh
tools/test-rex/run.sh user@test-host
tools/test-rex/run.sh --ui user@test-host
CLACK_REX_UI_DEFAULT=mosh CLACK_REX_DEVICE_TYPE="iPhone 13 mini" tools/test-rex/run.sh --ui user@test-host
```

The UI runs use XcodeGen and a fresh simulator. They check the SSH fingerprint in the app, open the pane list from the toolbar in both orientations and from Hosts, and verify returning to an existing pane without creating a duplicate tab. They also cover preview, a new window, rename, a live request for input across tabs, detach and return after relaunch. The last command exercises **Open with → Rex** on a Mosh profile. It only connects over Rex. The script removes the simulator and test servers when it exits.

The core suite covers creation, resize, immediate detach, live output during a reattach, two-client ownership and preview, a stale selection, new windows, rename, working directory, a full-screen terminal over a shell, live reports across two clients and sibling panes, and a burst of 24,000 lines followed by exit. Synthetic fixtures also split color sequences, UTF-8 and alternate-screen state across the snapshot boundary.
