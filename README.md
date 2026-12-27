# aeon

A daemon for the Mac through which a phone watches and drives Antigravity Desktop App, Codex,
DeepSeek Harness and Claude Code sessions over [iroh](https://iroh.computer): direct QUIC with NAT
traversal, a relay as the fallback, mDNS on the local network. Pairing is by public key, with no
open ports. The iPhone app and the Mac menu bar app are both called Aeon. The daemon runs on a
Linux server too (Debian, Ubuntu): see "Linux server".

Aeon is free and open source (MIT or Apache-2.0, at your choice; see "License"). It is an
unofficial project, not affiliated with or endorsed by Google, OpenAI, DeepSeek or Anthropic; Claude and
Claude Code are trademarks of Anthropic. Aeon reaches Antigravity Desktop App and DeepSeek
Harness through their plugins (see "Antigravity Desktop App" and "DeepSeek Harness"), only runs
the Claude Code you installed and signed in to yourself, and never touches your sign-in data (see
"How Aeon treats Claude").

## Supported harnesses

The tiers below reflect active development priority and how quickly each harness tracks upstream
changes:

| Tier | Harness | How it connects | Support & status |
| --- | --- | --- | --- |
| **Tier 1 (target)** | **Antigravity Desktop App** (`agy`) | `aeon-agy` sidecar plugin ([agy-plugin/](agy-plugin/)) over `agents.sock` | Primary focus, actively built toward full coverage. Today: live sessions and transcripts, new sessions in a folder you choose, messages, answers to questions, model and effort, `/compact`, Stop (via the `PreInvocation` hook), search, images, and pinned order. Permission modes, approvals and changes to queued messages stay on the Mac. |
| **Tier 2** | **DeepSeek Harness** (`dsh`) | `aeon-dsh` plugin ([dsh-plugin/](dsh-plugin/)) over `agents.sock` | Actively maintained on macOS. Messages, Stop, queued messages and "Send Now", compaction, permission presets, model and effort, approvals and questions synced with DSH's window, and launching DSH in the background when closed. macOS only; no plan mode. |
| Preview | **Codex and Codex Desktop** (`codex`) | Built-in [App Server client](daemon/src/agents/codex.rs), off by default | Saved threads, search, new sessions, model and effort, attachments, changes, approvals, questions, Stop, queued messages and compaction. Follow open Desktop chats and queue messages without restarting Desktop. The optional Aeon plugin adds command approvals, Send Now and a Stop request at the next tool call. |
| **Tier 3** | **Claude Code** (`cc`) | Built-in CLI runner + `aeon` mod ([plugin/](plugin/)) over `bridge.sock` | Full existing integration stays in the repository (macOS desktop, terminal, headless `claude -p`, Linux server, permissions/questions/plans, queued messages and "Send Now", compaction, limits, pinning, Claude Sync), now in maintenance mode: the author's Anthropic account was banned without a stated reason and support has not responded, so new Claude Code features and prompt fixes for upstream changes are no longer guaranteed. Pull requests are welcome (see "Claude Code (Tier 3)" below). |

Harnesses can be toggled per host: in the Mac menu bar app under **Agents** (`Claude Code`,
`Antigravity`, `Codex`, `DeepSeek Harness`), from a terminal with `aeond agents`,
`aeond agents enable <agent>` and `aeond agents disable <agent>` (persisted in `agents.json`;
aliases `cc`, `agy`, `codex-desktop`, `dsh`), or for a single run with `aeond serve --agents agy,dsh`.

## Installing

On a Mac or a Linux server, from the latest release:

```bash
curl -fsSL https://aeon.annexflow.tech/install.sh | sh
```

On a Mac it puts Aeon.app, the menu bar app that runs the daemon, in `/Applications`, and the
`aeon` mod into Claude Code; on Linux, `aeond` with a systemd service (see "Linux server"). Run
it again to update: before restarting the daemon, it waits for the runs Claude does for the phone
to end. The script is [scripts/install.sh](scripts/install.sh), with its options at the top. It
checks what it downloads against the release's checksums; the Mac's app is signed with Developer
ID and notarized by Apple. To build from source, see "The menu bar app" and "Linux server".

The users of one Mac share the app in `/Applications`: each runs it with a daemon, a key and
pairings of their own. Whoever installed it updates it. Another user who runs the script uses it
as it is when it is already that release, and otherwise replaces it with `sudo`, which asks for an
administrator's password and keeps the app its owner's. The other users' Aeon keeps the version it
started with until it updates itself (see "Updates") or they reopen it.

### Updates

The daemon keeps itself up to date. Every six hours it asks GitHub for the latest release, and when
that one is newer, it downloads the release's `install.sh`, checks it against the release's
checksums and runs it, once it runs no Claude for a phone, no session open on the Mac is in a turn
and no decision waits. The script then updates as it does when you run it. This works for what the
script installed: Aeon.app in `/Applications` on a Mac, `aeond` in `/usr/local/bin` (or
`~/.local/bin`) with its service on Linux. On a Mac where the app belongs to another user, the
daemon waits until they have installed the release, then restarts in it. A daemon built and run
otherwise only says in its log that a release is out.

```bash
aeond update                # check now and install a newer release once the daemon is free
aeond update --check        # only say whether there is one
aeond update --mode check   # check, but install only on `aeond update`; --mode off: don't ask GitHub
```

On a Mac, the Aeon menu has the same under Updates ("Update Automatically", "Check for Updates"),
and "Update to …" when a release is out. The iPhone and Mac apps have it for the computer they
show, a server too, in Settings › Updates: the version, Check Now, Install, and the mode (Install
Automatically, Only Check, Don't Check). `--mode auto` is the default. The script's output is in
`update.log` in the daemon's home (`~/Library/Application Support/aeond` on a Mac,
`~/.config/aeond` on Linux).

## Antigravity Desktop App (the `aeon-agy` plugin)

With Antigravity Desktop App on the Mac, the phone works in its sessions too. The list shows them
beside the other agents, marked "Antigravity". To start a session, choose a folder on the Mac.
When you send the first message, Aeon uses the closest Antigravity project that contains the folder.
If there is none, Aeon adds a project for that folder in `~/.gemini/config/projects/`. If you moved
the folder, the old project keeps its own sessions and permissions.

The `aeon-agy` plugin ([agy-plugin/](agy-plugin/)) runs as a sidecar with a
`PreInvocation` hook and serves Antigravity's sessions to the daemon over `agents.sock`:

- live transcripts, new sessions, messages, model and effort,
  `/compact`, Stop (through the `PreInvocation` cancel hook), search, images, and pinned order;
- when Antigravity asks questions, you can pick options, write your own answers or skip questions
  on the phone. Answering on the Mac closes the card on the phone too.

Installing: choose "Add Aeon to Antigravity" in the Aeon menu; after an update of Aeon brings a
newer plugin, the menu says "Update Aeon in Antigravity". From a clone, with `tsc` installed:

```bash
scripts/install-agy-plugin.sh
```

This puts the plugin in `~/.gemini/config/plugins/aeon` and enables the `aeon/aeon-agy` sidecar in
`~/.gemini/config/config.json`. The plugin reads no Antigravity sign-in data. It talks to
Antigravity's local language server and the Aeon daemon on the Mac.

## Codex and Codex Desktop

Sign in to Codex on the computer that runs Aeon. Use a recent Codex CLI with App Server
(`0.178.0` was tested). In Aeon's menu bar app, turn on **Agents › Codex**, or run
`aeond agents enable codex`. Paired devices can then see the local threads Codex lists for
your account. Pick Codex for a new chat or open a saved thread. From a paired terminal,
`aeon start codex "$PWD" "Explain this project" --mode read-only` prints the new thread's id.

On your iPhone, press and hold a Codex chat and choose **Pin** or **Unpin**. Drag a pinned
chat to change its position, or use **Move Up** and **Move Down** in the same menu. Use manual
sorting for pinned chats in Desktop to see the same order. Aeon checks for changes from Desktop
every four seconds. Older Codex versions without the section API can show pins but cannot change
them from the phone.

From a paired terminal, use `aeon pin <id>`, `aeon unpin <id>`, `aeon pin <id> --before <other-id>`
or `aeon pin <id> --last`.

**If Desktop is already running**, open the chat on your phone. Aeon checks for changes
every few seconds. You can send a message while Codex works or between turns. The message
goes into Codex's own queue. You can edit it or take it back until Codex picks it up.
After a successful turn, Desktop starts the next one. An idle chat can take several
seconds to pick up a message. If you interrupt a turn, check the queue before sending again.
Codex keeps pending messages even if you quit Aeon.

This works with Desktop's private App Server and the same Codex home. Desktop keeps control
of the current turn and its settings. No restart or Accessibility permission is needed.
The queue API is experimental.

**To use Send Now, request a stop or answer command approvals without restarting Desktop**,
install the optional [Aeon plugin](codex-plugin/aeon) on the Mac. With Aeon in
`/Applications`, run these commands from the repository root.

```sh
codex plugin marketplace add "$PWD/codex-plugin"
codex plugin add aeon@aeon-local
```

If you already added the marketplace, run just the second command to update the plugin.
If hooks are disabled, `codex features enable hooks` turns them on for all plugins.
In Codex, open **Settings › Hooks** and review the Aeon hooks you want to trust.

For **Send Now** and **Stop**, trust `PreToolUse`, `PostToolUse` and `Stop` in Aeon 0.2.0 or
later. Update Aeon on the Mac and the phone. Open the active chat and allow a few seconds
for the buttons to appear.

- Tap **Send Now** on a queued text message. The plugin passes it to Codex as context
  for the next model step. If Codex is finishing, the plugin asks it to continue the
  same turn with your message. It may appear only in Aeon. If no hook runs, the message
  stays in the normal queue.
- Tap **Stop** to ask Codex to finish and block further tool calls in this turn.
  A running command or response can still finish. Aeon shows the request until the turn ends.
  Check the queue for messages that could start another turn.

For **command approvals**, trust `PermissionRequest`. It applies to new shell command
approvals in Codex sessions using this plugin, including the CLI. It cannot answer a
dialog already on screen. By default, keep the chat open on the phone.
**Where to Answer** also lets you send requests to the phone first or
keep them on the Mac.

Check the folder and command before tapping **Allow** or **Deny**. Each answer applies
once. **Decide on Mac** sends the question back to Codex. Codex also asks in its own
window if Aeon is unavailable or nobody answers within a minute. File edits, MCP tools
and questions stay in Codex. Remove the plugin with `codex plugin remove aeon@aeon-local`.

**For immediate interruption, native steering, compaction and other decisions in Desktop**,
use a shared App Server.

1. Under **Agents › Codex**, choose **Open Desktop with Aeon**. If Desktop is running,
   choose **Reopen with Aeon after Quit**, finish your work and quit Desktop with ⌘Q.
   Aeon waits for you to quit, then opens it once. A turn already running on Desktop's
   private server stays there.
2. Look for **Desktop on shared server** in Aeon. Open the same chat on the phone.
   Use Aeon's menu again after quitting Desktop. Opening it from Finder can start a
   private server even while the shared server is running.

The shared server uses a launch setting tested with Desktop 26.1212.21740 (ChatGPT on macOS).
It can change in a Desktop update. If needed, Aeon asks Desktop's bundled CLI to start
Codex's local App Server daemon. Codex can install a copy under
`$CODEX_HOME/packages/app-server-daemon`. It keeps running when Aeon quits. To stop it,
finish all shared turns, quit Desktop and run `codex app-server daemon stop`.

- With a shared App Server, Aeon can follow a thread open in Desktop, answer questions and
  approvals, send a message into a running turn with **Send Now**, and stop it. The first answer
  to an approval counts. Secret questions stay in Codex.
- Without a shared socket, Aeon starts `codex app-server` over pipes. It can also continue
  saved chats once their writer releases them. Aeon never forces a takeover.
- New threads default to **Workspace Write** with approvals on request. Choose **Read Only** for
  a narrower sandbox. A resumed thread uses the settings Codex returns unless you choose a mode.
  Model, effort and mode changes apply to the next turn you start from Aeon.
- For turns on Aeon's own or a shared server, messages wait in Aeon's memory until delivery.
  Wait for work to finish before disabling Codex or restarting Aeon. Either drops the queue
  and stops a private App Server.

Aeon looks for the shared socket in `$CODEX_HOME/app-server-control/app-server-control.sock`
(`CODEX_HOME` defaults to `~/.codex`). To choose another socket, set `AEON_CODEX_SOCKET` for
`aeond`. To choose the CLI executable, set `AEON_CODEX_BIN`. No plugin is needed.

## DeepSeek Harness (the `aeon-dsh` plugin)

With DeepSeek Harness (DSH) on the Mac, the phone works in its sessions too. The list shows them
beside Claude's, marked "DeepSeek Harness", and a new session starts in either agent: the picker
over the folders. The `aeon-dsh` plugin ([dsh-plugin/](dsh-plugin/)) runs inside DSH's host
process and serves its sessions to the daemon over the socket `agents.sock`, next to
`bridge.sock`:

- messages, Stop, queued messages and "Send Now", compaction, the permission preset, the model and
  its effort: all through DSH's own controls, as its window has them;
- DSH's approvals and questions go to the phone and to DSH's window at once: the first answer
  counts, and the other one's card closes;
- with DSH closed, its sessions stay in the list, and opening one opens DSH's app in the
  background.

Installing: open DSH once (it makes its profile then), quit it, and choose "Add Aeon to DeepSeek
Harness" in the Aeon menu; after an update of Aeon brings a newer plugin, the menu says "Update
Aeon in DeepSeek Harness". DSH takes plugins only while it is closed, through its own CLI. From a
clone, with DSH closed and `tsc` installed:

```bash
scripts/install-dsh-plugin.sh
```

The plugin reads neither DSH's sign-in nor its keys and talks only to the daemon on the Mac; DSH
talks to the model's provider as it does without Aeon.

## The iPhone and Mac apps

```
mobile/             the Rust core for iOS and the Mac: iroh and the protocol, exported to Swift through uniffi
ios/AeonCore/       Swift package: the core's xcframework, protocol types, RemoteHost/RunChannel
ios/Aeon/           the SwiftUI apps (they look and navigate like NewChat):
  Aeon/             the iPhone's own code
  AeonMac/          the Mac's own code
  Common/           what both compile: the models, the session list, the transcript
ios/AeonChat/       the iPhone's chat: the open one, or ForeskoChatSDK in the official build
scripts/build-ios-core.sh — builds the xcframework and the Swift bindings
```

The Mac app (the `AeonMac` scheme) is a client like the phone, in the App Store's sandbox: it
drives Claude Code on this Mac and on others. The daemon stays in the menu bar Aeon, which also
pairs the Mac app with this Mac without a code; another Mac or a server it takes by the pairing
link or its QR code through the camera. In its window: the sessions by what needs you, what works
and by folder (⌥⌘↑ and ⌥⌘↓ go through them), the chat with Claude's decisions, plans and questions
(↩ allows, ⌘⌫ denies, esc explains, ⌥↩ allows all that wait at once), the changes with comments on
lines, ⌘K over sessions and messages, a new session with the model card. In the menu bar: what
waits, with Allow and Deny, and notifications with the same buttons.

```bash
./scripts/build-ios-core.sh
open ios/Aeon/Aeon.xcodeproj
```

### Build it for yourself

The app's signing is in `ios/Aeon/Signing.xcconfig`: the author's team and bundle id. Put your own
next to it, in `Signing.local.xcconfig`: git doesn't see it, and its settings override the
author's, so neither the project nor `Signing.xcconfig` needs editing.

```bash
cp ios/Aeon/Signing.local.example.xcconfig ios/Aeon/Signing.local.xcconfig
# put in your team (DEVELOPMENT_TEAM) and any bundle id of yours (AEON_BUNDLE_ID)
```

- **A free Apple account** (Personal Team) can't sign an app that takes pushes: uncomment
  `CODE_SIGN_ENTITLEMENTS =` in your file. The app then has no notifications and runs for 7 days,
  after which it has to be installed from Xcode again.
- **With a paid Apple Developer membership** the Mac sends the pushes itself, with your key.
  Create an APNs key (Certificates, IDs & Profiles → Keys → "+" → Apple Push Notifications
  service) and put the downloaded `AuthKey_<id>.p8`, not renamed, in the daemon's folder on every
  machine the phone is paired with: `~/Library/Application Support/aeond/` on a Mac,
  `~/.config/aeond/` on Linux. The app tells the daemon its token, team and bundle id itself, and
  sends builds from Xcode to APNs' development environment by itself. To check: Settings ›
  Notifications › Send a Test.
- The author's push relay won't help your build: it pushes only to the App Store app. You can run
  your own (see "Push relay") and put its host in `AEON_PUSH_RELAY_HOST` in your file: then only
  the relay needs the APNs key, not every machine.
- It builds with the open chat of `ios/AeonChat`; the closed `ForeskoChatSDK` is only for the
  official build (see "The app's chat").
- The Mac app keeps its own entitlements (`AeonMac.entitlements`) whatever your file says: the
  sandbox and the keychain group its key lives in, which Xcode signs with a development profile
  of your team.

What the app does:

- Pairing: a QR code from the Mac's menu ("Pair a Phone…"), a pasted link, or opening an
  `aeon://pair?…` link.
- The Mac's sessions, the transcript live, sending messages, Allow/Deny on a tool's card,
  stopping, a new session in a folder.
- Pinned sessions as in the Claude desktop app's sidebar, in its order. A session's menu (a long
  press on the iPhone, a right click on the Mac) pins it there or unpins it; the Mac does it
  through any session open in the desktop app, so one must be.
- Laid out like NewChat: on iPhone the session lies over the list in a drawer (swipe sideways or
  "≡"), on iPad the list is at the side; search and settings take the whole screen. A new session
  is an empty chat: the folder over the field, the mode and model in it, and the first message
  starts it. Pick a recent folder or tap **Browse** to open folders on the paired computer.
  Tap **Choose** inside the folder where you want the session to start.
- The composer as in Codex: a card with the text on top, the mode and model at the bottom left,
  and a round button on the right (send, and while Claude works, stop); over it, a line with where
  the session runs. Dictation is the keyboard's microphone button.
- The model chip in the field opens the "Model & Effort" card, as in the desktop app: effort on a
  scale (low to max, each model with its own levels and default), ↯ for fast mode on models that
  have it (faster, but dearer), ↺ for all defaults. The models are those of Claude on the Mac:
  Claude Code sends the list (Default, Opus, Fable, Sonnet, Haiku, and older versions under "Other
  Models"); a model without effort has only "thinking" on or off. The mode, model, effort and fast
  mode picked are remembered: new sessions start with them, and so do those where they weren't
  changed.
- "/" at the start of the field opens the session's commands, as in Claude Code on the Mac:
  skills, plugins' commands and your own, and the built-in ones that work without the Mac's window
  (`/compact`, `/init`, `/security-review`…). The one picked goes into the field, its arguments
  after it. Claude Code on the Mac sends the list, from the sessions open there and the daemon's
  runs; for a folder where nothing was opened yet, the phone gets another's latest list.
- "+" in the field attaches photos (from the library or the camera) and files. Each goes to the
  Mac at once, into `~/Library/Application Support/aeond/uploads/` (kept for a week), and the
  message names it with a line `[Attached: <path>]`; Claude reads the file itself, images and PDFs
  too. Claude started by the daemon gets the folder through `--add-dir`, and the mod lets sessions
  on the Mac read it without asking. Photos go as JPEG up to 2048 px.
- Images: those pasted into a message on the Mac show in its bubble, in their own proportions;
  photos sent from the phone, the same; screenshots and images Claude read, in the step's details.
  A tap opens an image full screen: pinch or double-tap to zoom, share or save. Lines come without
  the images' bytes, only their size; the phone asks the Mac for an image when it shows it, and
  caches it.
- System colors and font, light and dark. Needs iOS 26.
- Offline first: the session list and the history of every session opened are kept on the phone
  (SQLite in Application Support, not backed up to iCloud; sessions not opened for a month are
  removed). The app opens at once with what it kept and catches up from the last line it knows;
  without a connection everything can still be read. A message written without the Mac waits in a
  queue ("Will send when the Mac is back") and goes when the Mac returns.
- Several Macs: the Mac is picked over the session list, and there and in the settings is
  "Connect a Mac or Server". A pairing link of another Mac adds it rather than replacing.
- Paging: the list comes 50 sessions at a time, the next once its end is in view; a session opens
  from its last lines (up to 1500 from the cache or 400 from the Mac), and earlier ones load by
  themselves as the feed nears the top, 500 lines at a time: they go in above what was read, and
  the feed stays put.
- Subscription limits: over the session list, the "5 h" and "Week" windows with the percentage
  and the reset time, more in the settings. The figures come with Claude's own requests on the
  Mac (the `rate_limit_event` event in the daemon's runs, and `$.session.usage()` /
  `session.measure` in the mod), so nothing is asked separately; a reading older than 30 minutes
  is marked with its time, and without a connection the last one kept shows.
- No polling: while the app is in front, the Mac sends every change itself (`watch_sessions`);
  a session gets new lines from file system events. In the background the app keeps nothing open:
  half a minute later the Mac asks its permissions itself again.
- Where to answer (Settings › Where to Answer, kept on the Mac for every device): Claude's
  permissions, questions and plans come to the phone while the session is open there; or to the
  phone first, with a push, and to the Mac after 3 minutes without an answer; or only on the Mac.
  A question that waits on the Mac shows in the phone's chat with where to answer it.
- Notifications (Settings › Notifications): when nobody has touched the Mac's keyboard and mouse
  for a couple of minutes and a session waits for a decision (a permission, an answer to a
  question, a plan to approve), the phone gets a push with the session's name and what it waits
  for; a tap opens the session where the decision waits. The second switch, "When Claude
  Finishes", is a push at the end of a turn with Claude's question and recap from the next-step
  card, its last words, or the error that stopped it; for sessions started from the phone, also
  while the Mac is in use, as the Mac doesn't show them. While a session is open on the phone,
  there are no pushes about it. Claude's question in a run started from the phone while the app is
  in the background is a push too, also while the Mac is in use: only the phone can answer it.
  Pushes go through Apple (APNs) one of two ways, as the phone says. An app the developer built
  for themselves gives the Mac its token, and the Mac sends the pushes itself. That needs the
  developer team's APNs key: Certificates, IDs & Profiles → Keys → "+" → Apple Push Notifications
  service; the downloaded `AuthKey_<id>.p8` goes, not renamed, in
  `~/Library/Application Support/aeond/` (more in "Build it for yourself"). The App Store app
  needs no key: it gives the Mac a handle from the push relay (see "Push relay"). "Send a Test"
  in the settings checks the whole chain.
- Sessions open on the Mac are marked "on Mac" / "in Terminal": messages, Stop and permissions go
  to that Claude through the mod, and the mode and model come from that session.
- The app's chat is the `ios/AeonChat` package (see "The app's chat"): without access to the
  closed SDK the app builds with the open chat.
- Simulator: Apple Silicon only (the core is built for `aarch64-apple-ios-sim`).
- The phone's key and the Macs it is paired with are kept in the Keychain.

## The menu bar app

The installer (see "Installing") brings the release's. To build it yourself:

```bash
./scripts/build-app.sh && open "dist/Aeon.app"
scripts/install.sh --from dist              # the build in /Applications, as the installer does
```

A helmet in the menu bar; a dot next to it means a phone is connected. The `aeond` daemon lives
inside the `.app` and runs as its child process:

- the status (online through a relay, or LAN only), devices marked "connected", Claude runs under
  way, the number of Claude sessions reached through the mod;
- "Pair a Phone…" opens a window with a QR code and a timer, and after pairing shows the device's
  name;
- removing a device drops its connections at once;
- picking `claude` by hand, "Open at Login" (SMAppService), the log in
  `~/Library/Logs/aeond.log`;
- Updates: the version, "Check for Updates", "Update Automatically", and "Update to …" over the
  menu when a release is out (see "Updates");
- Agents: enable or disable `Claude Code`, `Antigravity`, `Codex` and `DeepSeek Harness` live;
- with Antigravity on the Mac, "Add Aeon to Antigravity" (see "Antigravity Desktop App");
- with DeepSeek Harness on the Mac, "Add Aeon to DeepSeek Harness" (see "DeepSeek Harness").

`build-app.sh` builds the Antigravity and DSH plugins the app carries with `tsc` (`npm install
--global typescript`).

The app takes `PATH` from a login shell (`$SHELL -ilc`), so that the daemon and Claude's tools
see what they see in a terminal. The daemon holds a pipe on its stdin and exits with the app, even
if the app crashed. If a daemon is already running from a terminal, the app doesn't start a second
one and only shows the status (the `daemon.lock` lock, exit code 75). The daemon writes a snapshot
of its state to `status.json` every 2 seconds, and the app reads it.

## Running from a terminal

```bash
cargo build --release
./target/release/aeond serve          # in one terminal
./target/release/aeond pair           # in another: a QR code for 10 minutes, single use
```

`claude` is looked for in `PATH`, then in `~/.local/bin` and `~/.claude/local`, then in the copy
built into the desktop app. To name it: `--claude-bin` or `CLAUDE_BIN`. The CLI must be signed in
(`claude` → `/login`), or runs return "Not logged in".

Testing without a phone:

```bash
./target/release/aeon pair 'aeon://pair?id=…&token=…'
./target/release/aeon ls
./target/release/aeon tail <session-id>
./target/release/aeon run "what next?" --session <session-id>
./target/release/aeon run "hello" --cwd ~/code/project
./target/release/aeon say <session-id> "hello"          # into a session open on the Mac
./target/release/aeon stop <session-id>
./target/release/aeon tail <session-id> --answer allow  # answer its permissions
./target/release/aeon attach <session-id>               # take over a daemon run under way
./target/release/aeon upload screenshot.png             # prints [Attached: <path on the Mac>]
```

Managing devices: `aeond devices`, `aeond revoke <name|id>`. The daemon's data:
`~/Library/Application Support/aeond/` (the key, `devices.json`).

## Linux server

The server needs a signed-in `claude` (`claude` → `/login`, or `claude setup-token`). From the
latest release (x86_64 or arm64):

```bash
curl -fsSL https://aeon.annexflow.tech/install.sh | sh -s -- --name Annex   # /usr/local/bin, the aeond service
aeond pair                                 # a QR code in the terminal
```

Or from a copy of the repository, with Rust and a C compiler: `scripts/install-linux.sh`, with
the same options, builds it and installs it the same way.

The phone pairs with it as with a Mac: "Connect a Mac or Server" and the camera on the QR code in
the terminal (or the link under it). The name (`--name`) is kept in `~/.config/aeond/name`: a
server's host name is often the provider's serial. Running either script again updates and
restarts the service, once the runs Claude does for the phone end (`--now` doesn't wait). As root the service is a system one (`systemctl status aeond`,
`journalctl -u aeond`); as another user, a user service, kept running with
`loginctl enable-linger`. The service gets the `PATH` of whoever installed it: Claude and its tools
find what they find in a terminal.

How it differs from a Mac:

- The daemon's data is in `~/.config/aeond/`, and mDNS is off (`--no-mdns`): the phone is not on
  the server's local network, so it connects directly through NAT or through a relay.
- "Nobody uses it" means the terminals: nobody typed in any of them (`/dev/pts`, as `w` reads it)
  for two minutes, or there are none. Then, as on a Mac, decisions are held for the phone and go
  as pushes.
- Pushes go as from a Mac: through the push relay for the App Store app, or straight to APNs for
  a build of your own, with its key `AuthKey_<key id>.p8` in `~/.config/aeond/`.
- Sessions open in a terminal on the server (tmux, SSH) are driven through the mod, as on a Mac:
  `--with-mod` of either script installs it into the server's Claude Code.
- There are no pinned sessions and no desktop window: those are part of the Claude desktop app.

## Push relay (`aeon-push`)

Only the app's developer has the APNs key, so the Mac of someone using the App Store app can't
send pushes itself. The push relay sends them for it: a small service with the developer's key. It
is built to know as little as it can, and so that nobody can use it to write to anyone but their
own phone (the API and formats are in `proto/src/push.rs`):

- The phone registers its token with the relay for each Mac it is paired with and gets a handle:
  the token and that Mac's id, sealed with the relay's key. The Mac gets only the handle and never
  sees the token. The relay keeps no list of phones: all it needs is in the handle.
- The Mac signs every push request with its node key (the one the phone knows it by). The relay
  takes it only from the Mac the handle was made for, and only if the request's time is within 10
  minutes of the relay's clock.
- The Mac seals a push's words with a key the phone gave it (ChaCha20-Poly1305). The relay sees
  only the ciphertext and the push's kind (a decision, a finished turn, a test), and writes the
  words for the screen itself: "Claude is waiting for you". The notification service extension on
  the phone opens the ciphertext and puts the real words in their place. So nobody can send
  arbitrary words through the relay.
- Limits: per phone (30 pushes in a row, then one every 10 s), per Mac, per address and for the
  whole relay. A token APNs called unknown isn't pushed to again for a week, or until the phone
  registers it anew.
- A phone that unpairs a Mac revokes its handle, and every handle made before it for that Mac and
  that phone stops working. Unrevoked, a handle lasts 180 days.

It runs with Docker Compose (`push-relay/compose.yaml`; the image is built from the repository by
`push-relay/Dockerfile`). TLS is the job of a proxy in front; the service listens on
`127.0.0.1:8470`:

```bash
cd push-relay
# in compose.yaml: the team (AEON_PUSH_TEAM) and the app's bundle id (AEON_PUSH_TOPIC)
mkdir -p data && sudo install -o 10001 -g 10001 -m 600 /path/to/AuthKey_<key id>.p8 data/
sudo chown 10001:10001 data && sudo chmod 700 data
docker compose up -d --build
curl http://127.0.0.1:8470/health   # {}
```

`data/` is the service's home and stays out of git: the APNs key, `handle.key`, which the service
makes itself (a new one voids every handle, and phones register again), and `revoked.json` with
the revocations, which holds only hashes. The container runs as a user of its own, with a
read-only filesystem but for `data/`.

In front of it goes a proxy with TLS that puts the client's address in `X-Real-IP`, Caddy for one:

```
push.example.com {
	reverse_proxy 127.0.0.1:8470 {
		header_up X-Real-IP {remote_host}
	}
}
```

Without that header the per-address limits would see only the proxy's address; nobody can send it
around the proxy, as the port is open on `127.0.0.1` only. Better give the relay an APNs key of its
own and, if Apple's developer site allows, limit it to one bundle id. To update: `git pull`, and
`docker compose up -d --build` again.

The app registers with the relay when its build names one: `AEON_PUSH_RELAY_HOST` in
`ios/Aeon/Signing.xcconfig`, only the host, `push.example.com`, no `https://` (in an xcconfig `//`
starts a comment). Empty, and each machine sends pushes with its own key, as before. With a host,
the app gets a handle from the relay for each Mac, gives each Mac its handle and a key of its own,
and gets the handles anew once a day; when a Mac or the notifications are turned off, it revokes
them. The notification service extension (`ios/Aeon/Notifications`) opens the ciphertext with the
key from a Keychain group it shares with the app. The relay pushes only to its own team's app with
its bundle id.

## The protocol (`aeon/0`)

One iroh connection, a bidirectional stream of its own for every request, NDJSON on the stream.
The client writes a `Request`, the daemon answers with `Response` frames. The types are in
[proto/src/lib.rs](proto/src/lib.rs). The main requests are below; every request, field and frame
is in [llms.txt](llms.txt).

| Request | Response |
|---|---|
| `hello` | `hello {host_name, paired}` (open to anyone) |
| `pair {token, device_name}` | `paired` (open to anyone; the token is single use) |
| `list_sessions {limit, before_ms?}` | `sessions {sessions, more}`: id, title, cwd, branch, entrypoint, running; `before_ms` for the next page |
| `watch_sessions {limit}` | `sessions {sessions, more}`, `limits {windows, observed_at_ms}`, then `sessions_changed {sessions, removed}` and new `limits` on every change |
| `subscribe {session_id, from_line \| tail, timeline}` | `record {line, time, items, meta}` × N, `caught_up {next_line, first_line}`, then new `record` live; without `timeline`, `entry {line, entry}` |
| `history {session_id, before_line, limit, timeline}` | `record` × N (the lines before `before_line`), `history_end {from_line}` |
| `list_folders {path?}` | `folders {path, folders}` gives the names of the subfolders at that path or in the home folder |
| `list_agents` | `agents {agents}`: the agents whose sessions the daemon serves (Claude Code first), each with its permission modes in its own menu's order; `list_models {agent}` and `list_commands {cwd, agent}` give its models and slash commands |
| `run {session_id \| cwd, prompt, permission_mode, model, events}` | `run_event {event}` (a turn begins and ends, the agent thinks, compacts, leaves work in the background), `permission_request`, `run_finished`; without `events`, `claude {event}` (raw stream-json) in place of `run_event` |
| `desktop {session_id, action}` | `done`; `action`: `message {text, id?}`, `interrupt`, `compact`, `set_mode {mode}` (only below the current one), `override {model?, effort?, title?}` (the model and effort over the Mac's menu; neither, to lift it). A message during a turn waits for its end |
| `reply {session_id, request_id, reply}` | `done` or `error`: answers a `permission_request` with one of the replies its `ask` offers (`allow`, `allow_always`, `deny`, `answers`, `approve`, `revise`), or `pass` to leave it to the Mac |
| `upload {name, data}` | `uploaded {path}`; `data` is base64, up to 20 MB |
| `withdraw_message {session_id, id}` | `done`, or `error` if Claude has already taken it: takes back a message waiting for the turn to end |
| `edit_message {session_id, id, text}` | `done` or `error`: other words for a message waiting for the turn to end |
| `claude_inventory` | `claude_inventory {inventory}`: projects with a git remote and memory files, skills, mods, `settings.json` |
| `claude_read {paths}` | `claude_files {files}`: projects' memory and skills only, `data` in base64 |
| `claude_write {files?, settings?, plugins?}` | `claude_written {written, plugins}`: files with their times, settings keys, mods through `claude plugin` |

Transcript lines come "light": images have no bytes (`omitted_bytes`), texts over 24 KB are cut,
records the phone doesn't draw (`api-request-*`, file snapshots) come as one type, and service
fields such as `toolUseResult` are dropped; line numbers are kept. The files on the Mac don't
change. The daemon remembers each transcript's summary and line offsets and reads only what was
appended, so the list and opening a session don't depend on the files' size.

`subscribe` also sends `desktop_state {open, busy, surface, compacts?, settings?}`: `open` is false
for a session open nowhere, and `settings` (`mode`, `model`, `effort`, `override_model`,
`override_effort`, `sets_mode`) are as the mod read them. It also sends `desktop_refused {error}`
(the mod couldn't change the mode or model), `permission_request` and
`permission_resolved {request_id}`, and `list_sessions` gives the field
`desktop {surface, busy, …}`. The daemon refuses `run` in a session open on the Mac.

During a `run` the client sends `message` (the next message) or `interrupt` on the same stream,
and answers its `permission_request` frames with `reply`. When the client closes its side of the stream, Claude finishes the turn under
way and exits.

## Security

- The daemon's Ed25519 key is in `secret.key` (0600). A phone joins the allowlist only with the
  single-use token from the QR code.
- Connections from unknown keys are closed at once unless pairing is open.
- `bypassPermissions` from the phone is refused unless the daemon runs with `--allow-bypass`.
- `session_id` is checked (hex and `-` only), and the working folder must exist.
- Only ciphertext goes through the push relay, and the relay takes requests only from the Mac a
  handle was made for (see "Push relay").

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Limitations

- Without the mod (or in a session Claude on the Mac doesn't hold open now) the phone continues it
  with its own `run --resume`. A session started from the phone runs so too, and shows in the
  desktop app's sidebar only after its first answer, once that Claude has exited, and only if the
  app is running then: the daemon hands it over with the app's own link, and the app comes to the
  front with the session open.
- While a session is open on the phone, the Mac shows no permission dialog until the phone answers
  or closes the session (then the question goes back to the Mac).
- Claude Code's mod API is in early access and may change between versions. So may DeepSeek
  Harness's plugin API: the plugin's `engines.dsh` names the DSH versions it takes.
- DeepSeek Harness's plan mode isn't one of its permission presets, and the phone doesn't show it.
- Antigravity Desktop App must be running. Change permission modes, approve tools and edit or
  unsend queued messages on the Mac. If Antigravity doesn't give the plugin a waiting question
  with distinct choices, answer it on the Mac too.
- A run started from the phone outlives its stream: if the connection drops mid-turn (the app went
  to the background), Claude goes on, its questions wait for the phone up to an hour, and the
  phone, back, takes the run over (`attach_run`): the questions, Stop and the live line come back.
- Pushes come if the developer team's APNs key is on the Mac, or the app's build names a push relay
  (see "Notifications" and "Push relay").

## Privacy

- The phone and the Mac talk directly over iroh: QUIC encrypted with the devices' own keys. When
  they can't reach each other directly, packets go through n0's public relays (iroh's developers),
  which see only ciphertext. So that the phone finds the Mac with no open ports, the Mac's id and
  its relay are published in n0's DNS service (`iroh.link`).
- When you browse folders for a new session, the computer sends the paired phone the current
  path and the names of its immediate subfolders. Browsing leaves file contents on the computer.
- Aeon's code has no analytics and no crash reports. Transcripts stay on the Mac; the phone keeps
  its cache to itself.
- Pushes go through Apple: either straight from the Mac with the developer's key, or through the
  push relay. The relay sees only the ciphertext, the handle and the push's kind, and keeps
  neither tokens nor words (see "Push relay"). It is the project's only server, and only the App
  Store app needs it.
- Claude Code sends its requests to Anthropic as it does without Aeon, under Anthropic's terms;
  Aeon adds nothing to them. Antigravity Desktop App and DeepSeek Harness send their requests to
  their models' providers in the same way.
- When you enable Codex, Aeon talks to the local Codex App Server. Codex sends messages and
  attachments to your chosen model provider under that provider's privacy policy. Aeon reads
  neither your Codex credentials nor your API keys.
- The daemon asks GitHub for its latest release every six hours and downloads it from there
  (see "Updates"). The request carries nothing but the daemon's version, in its `User-Agent`.
  `aeond update --mode off` stops it, as does Don't Check in the apps' Settings › Updates.
- The App Store app's privacy policy says the same for its users:
  [aeon.annexflow.tech/privacy](https://aeon.annexflow.tech/privacy/), in English and 17 other
  languages. Its source is [site/](site/privacy/index.html).

## Contributing

Pull requests are welcome. Before sending one, run `cargo fmt --all`,
`cargo clippy --workspace --all-targets -- -D warnings` and `cargo test --workspace` yourself: CI
runs on the author's own machines and skips pull requests from forks, so the author runs it for
yours after reading the change. How it all works and what is easy to break is in
[AGENTS.md](AGENTS.md), and what to check for each part is in
[`.agents/skills/check`](.agents/skills/check/SKILL.md). Commit messages and pull request titles
follow [Conventional Commits](https://www.conventionalcommits.org/): `fix(daemon): ...`, with the
scopes in [`.agents/skills/commit`](.agents/skills/commit/SKILL.md). Code, comments and docs are
in English; the interface is in English, with translations into the 17 languages of the privacy
policy. No real Claude is needed for testing: `scripts/fake-claude.py` stands in.

A bug goes in an issue (the form asks for versions and logs), a vulnerability privately (see
[SECURITY.md](SECURITY.md)). Everyone here keeps to the [code of conduct](CODE_OF_CONDUCT.md).

Everything builds, the iOS app included: only the official build's chat is closed, and without it
the app takes the open one (see "The app's chat").

### Repository layout

```
proto/   protocol types and NDJSON framing (goes into the iOS client through uniffi)
daemon/  aeond, the server on the Mac
mac/     Aeon, the menu bar app (SwiftUI); it runs aeond
plugin/  the aeon mod for Claude Code: ties the sessions open on the Mac to the daemon
dsh-plugin/  aeon-dsh, the plugin for DeepSeek Harness: serves its sessions to the daemon
agy-plugin/  aeon-agy, the plugin for Antigravity Desktop App: serves its sessions to the daemon
cli/     aeon, a terminal client in place of the phone, for testing
apns/    signing and sending pushes to APNs, shared by the daemon and the push relay
push-relay/  aeon-push, the push relay for the App Store app
scripts/install.sh     — installs or updates aeond from a release (see "Installing")
scripts/build-app.sh   — builds dist/Aeon.app
scripts/install-linux.sh — builds aeond on a Linux server and installs it as a systemd service
scripts/install-dsh-plugin.sh — adds the DeepSeek Harness plugin of a clone to DeepSeek Harness
scripts/install-agy-plugin.sh — adds the Antigravity plugin of a clone to Antigravity
scripts/fake-codex.py  — a local stand-in for Codex App Server, with no model or network
scripts/fake-claude.py — a stand-in for the Claude CLI, for tests that spend no tokens
```

### The app's chat

The official App Store app's chat is `ForeskoChatSDK`. It is a closed package: it is used only in
the official build and can't be opened. Every other build takes the open chat of `ios/AeonChat`,
under the same names (`ChatView`, `ChatMessage`, the `chat…` modifiers), so the app's code is the
same for both. The open one is plainer: Claude's answers with simple Markdown and code blocks, and
the composer over the keyboard without the frame-by-frame animation; the chat's rows (steps, your
messages, the turn's summary) are the same, as they are the app's own.

The package picks the chat when it is built, by an environment variable: `AEON_CHAT_SDK=1` takes
the SDK, anything else the open chat. The TestFlight workflow and the iOS check set it (the check
builds both); for Xcode to build with the SDK, you need access to its repository and
`launchctl setenv AEON_CHAT_SDK 1`, then a restart of Xcode (after a switch, File › Packages ›
Reset Package Caches).

## Claude Code (Tier 3)

Claude Code is in Tier 3 maintenance mode (see "Supported harnesses"). If you don't use it, you can
turn it off in the **Agents** menu or with `aeond agents disable cc`.

### The Claude CLI on the Mac

If you use Claude Code, the daemon runs `claude` headless, and that CLI must be signed in. Other
harnesses don't need `claude`. The copy inside the Claude desktop app isn't signed in on its own,
and the phone then gets "Not logged in". Install the CLI and sign in once:

```bash
curl -fsSL https://claude.ai/install.sh | bash
claude   # then /login
```

Then, in the Aeon menu: "Claude → Find Automatically" and "Restart Daemon".

### Sessions open in Claude on the Mac (the mod)

When a session is open in the Claude desktop app or in a terminal, the phone works right in it,
rather than starting a second Claude on the same history. The `aeon` mod ([plugin/](plugin/))
does this; Claude Code loads it into every interactive session. The mod:

- keeps a long request open with the daemon (up to 25 s), which returns as soon as a message or
  Stop comes from the phone, or the phone opens or closes the session: commands arrive at once,
  and an idle session calls the daemon a couple of times a minute. Without the daemon it polls
  less and less often, down to once in 30 s; no request ever holds up a turn;
- sends the phone's messages into the session as if typed there (`/command` runs the command),
  stops the turn on Stop, and tells the daemon which slash commands the session has;
- while the session is open on the phone, sends permission requests there. "Decide on Mac" puts
  the question back in the desktop's or terminal's own dialog; without an answer from the phone
  in 3 minutes it goes back there by itself. While nobody uses the Mac, permissions, Claude's
  questions and plans of any session wait for the phone up to an hour, and the phone gets a
  notification; as soon as someone works on the Mac again, the question goes back to its window.

The installer (see "Installing") puts it in on a Mac. By hand, once (sessions already open pick
up the mod once reopened):

```bash
claude plugin marketplace add Lavmee/aeon   # or the path of a clone
claude plugin install aeon@aeon
```

Installed from a clone, the mod is read straight from its `plugin/`: a change takes effect in
sessions started after it (or after `/reload-plugins` in an open one).

If the mod of the earlier name, `cc-remote`, is installed, remove it first, or both will poll the
daemon:

```bash
claude plugin uninstall cc-remote@cc-remote && claude plugin marketplace remove cc-remote
```

The mod talks to the daemon over HTTP on the Unix socket
`~/Library/Application Support/aeond/bridge.sock` (0600; the daemon also checks the process's
uid). Without the daemon every call fails quietly, and the session behaves as without the mod.
The mod leaves alone the runs the daemon starts itself (`AEON_DAEMON_RUN=1`) and headless
`claude -p` with no interface.

### Claude's memory and settings across computers

The phone carries Claude Code between any two computers it is paired with: Settings › Claude Sync.
From where to where, one way or both, and what exactly, by checkbox:

- projects' memory. Claude Code keeps it by the project's path, and paths differ between
  machines, so projects are known by their `git remote`: clone the project on the server, and its
  memory follows. The newer wins, deletions don't carry, and `MEMORY.md` merges line by line;
- skills (but `synced`, which the account syncs);
- mods: installed there from the same marketplace, and a folder marketplace from a clone of the
  same repository;
- `settings.json` keys: off by default, as they may hold paths.

The choice is kept per pair; "When the App Opens" syncs what is picked by itself, at most once in
15 minutes. The computers never talk to each other: each one's daemon gives its list
(`claude_inventory`) and reads and writes files (`claude_read`, `claude_write`), and the phone
decides what goes where. To see the list from a terminal: `aeon claude`.

### How Aeon treats Claude

Aeon is a remote for the Claude Code you already have. To stay within Anthropic's rules for
third-party apps ([Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance),
[Consumer Terms](https://www.anthropic.com/legal/consumer-terms)), it holds to this:

- It runs only your `claude`, as Anthropic ships it: Aeon doesn't bundle, ship or change it. You
  sign in to Claude yourself, with Anthropic's own sign-in (`/login`).
- It never reads, stores or passes on Claude's tokens or passwords, doesn't offer to sign in to
  Claude.ai through itself, and never calls Anthropic's API. It takes the subscription's limits
  only from Claude Code's own events (`rate_limit_event`).
- It spends your subscription or your API key, as if you were at the Mac. Aeon is free, sells
  nothing and pays for nobody.
- A person starts every turn: a message, an answer to a question, or a button on the phone. There
  are no scheduled runs and no automatic answers.
- There is no "Claude" and no Anthropic mark in its name or icon.

The mod and the daemon rely on what Anthropic doesn't promise to keep: Claude Code's mod API
(early access), the desktop app's tools (`ccd_session_mgmt`, `ccd_turn`) and its session files,
which the daemon only reads. An update of Claude may break some of it.

Changes that stray from these rules (reading tokens, calling unofficial APIs, running Claude
without a person) are not taken into the project, even if they work. Forks answer for themselves.

## License

At your choice: [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE).

Unless you say otherwise, whatever you send to the project is under the same terms: under both
licenses, with no additional terms.

`ForeskoChatSDK`, the official build's chat, is not part of the repository, and these licenses
don't cover it. The fonts of the landing page in `site/assets/` (Bricolage Grotesque, Instrument
Serif, JetBrains Mono, cut down to the page's characters) are under the
[SIL Open Font License 1.1](https://openfontlicense.org). Dependencies have their own licenses, mostly MIT and Apache-2.0, and MPL-2.0 for
uniffi. The app itself shows the libraries its core is built from and their licenses: Settings ›
Licenses. `scripts/licenses.py` writes the list; after a change to `Cargo.lock` run it again, or
the iOS check fails.
