# AGENTS.md

Notes for agents working in this repository. What aeon is, how it is built and how to use it is in
[README.md](README.md); here is what you need to change the code without breaking a working
installation.

## What it is made of

| Folder | What it is | Language |
| --- | --- | --- |
| `proto/` | the `aeon/0` protocol types and NDJSON framing | Rust |
| `daemon/` | `aeond`: the server on the Mac, iroh, running Claude, the bridge to the mod | Rust |
| `mobile/` | the Rust core for iOS (uniffi) | Rust |
| `cli/` | a terminal client in place of the phone, for testing | Rust |
| `apns/` | signing and sending to APNs, shared by the daemon and the push relay | Rust |
| `push-relay/` | `aeon-push`: the push relay for the App Store app | Rust |
| `ios/AeonCore/` | Swift package: protocol, connection, `RemoteHost`, `RunChannel` | Swift |
| `ios/Aeon/` | the iOS app (SwiftUI, iOS 26) | Swift |
| `ios/Aeon/Notifications/` | the notification service extension: opens the push relay's pushes | Swift |
| `ios/AeonChat/` | the chat: the open one, or the closed ForeskoChatSDK with `AEON_CHAT_SDK=1` | Swift |
| `mac/` | Aeon, the menu bar app; it runs the daemon | Swift |
| `plugin/` | the `aeon` mod for Claude Code: sessions open on the Mac | TypeScript |
| `scripts/` | building the iOS core and the Mac app, a stand-in for Claude | bash, Python |

Everything is called Aeon: the apps on the iPhone (`tech.annexflow.aeon`) and in the Mac's menu bar
(`tech.annexflow.aeon.mac`), the daemon `aeond`, the CLI `aeon`, the mod and marketplace `aeon`,
the protocol `aeon/0`, the link `aeon://pair`. Until 27.11.2026 the project was cc-remote: the
daemon `cc-remoted` with the folder `cc-remoted`, the mod `cc-remote@cc-remote`, the bundle ids
`tech.annexflow.ccremote` and `local.ccremote.menubar`. At start the daemon moves the `cc-remoted`
folder to `aeond` next to it itself (`move_old_home` in `daemon/src/store.rs`): the node key is the
id phones know the machine by. A new bundle id is a new app: its pairings, cache and push token are
its own, and the Mac asks for permissions and login items again. Don't change the bundle id again
without need. The old app speaks `cc-remote/0`, and the daemon takes that name too (`OLD_ALPN` in
`proto/src/lib.rs`), so that it works until the new one is installed and paired; `OLD_ALPN` can go
after that.

The protocol lives in three places at once: `proto/src/lib.rs`, `ios/AeonCore/Sources/AeonCore`
(`Request.swift`, `Response.swift`, `RunRequest.swift`, `Desktop.swift`) and `cli/`. Change one,
change all three. New fields are optional (`#[serde(default,
skip_serializing_if = "Option::is_none")]`): an old daemon and an old phone app must understand
new ones.

## Building and checking

```bash
cargo test --workspace                     # Rust: proto, daemon, cli
cargo clippy --workspace --all-targets
scripts/build-ios-core.sh                  # the xcframework for AeonCore (gitignored; build before iOS)
tsc -p plugin                              # the mod: types
claude plugin validate plugin              # the mod: the engine's check
scripts/licenses.py                        # the app's Licenses screen: after a change to Cargo.lock
scripts/build-app.sh                       # dist/Aeon.app (the daemon and the menu bar app)
```

The Swift core is tested on the simulator only: the xcframework has no macOS slice, and `swift
test` won't build. The package has two libraries (`AeonCore`, and `AeonPush` for the notification
service extension), so its tests are in the shared `AeonCore-Package` scheme, not the `AeonCore`
scheme. The tests expect the English texts whatever language the simulator speaks: hence
`-testLanguage en`.

```bash
cd ios/AeonCore && xcodebuild -scheme AeonCore-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -testLanguage en -testRegion US test
cd ios/Aeon && xcodebuild -project Aeon.xcodeproj -scheme Aeon -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

By name alone `xcodebuild` looks for the device on the newest iOS in Xcode, which may have no
iPhone 17 Pro (iOS 27 has its own models): then add the version, `name=iPhone 17 Pro,OS=26.5`.

Before saying "done", build the app with no warnings in your files, and run `cargo test
--workspace` if you touched Rust.

Without a Mac (an agent on a Linux server), Swift is checked by a GitHub Actions runner on the
owner's Mac: `scripts/setup-mac-runner.sh` installs it as a login agent (LaunchAgent, label
`aeon-ios`), and the `iOS` workflow (`.github/workflows/ios.yml`), on a push to `main` that touches
iOS, the core or the protocol, builds the core, runs `AeonCore`'s tests and builds the app. To run
it by hand: `gh workflow run iOS` (on a branch: `--ref <branch>`); to follow: `gh run watch`; the
errors: `gh run view --log-failed`. Xcode on that Mac keeps DerivedData, the compilation cache and
archives on an external disk (`/Volumes/LVM/Xcode`) the login agent can't write to: the workflow
gives `xcodebuild` places of its own (`-derivedDataPath`, `-IDECustomCompilationCacheLocation=…`),
and the TestFlight archive needs an `-archivePath` of its own. The runner needs the login keychain
(the git password for the private ForeskoChatSDK, signing): the script takes `SessionCreate` off
the plist the runner installs itself. A TestFlight build is `gh workflow run TestFlight`
(`.github/workflows/testflight.yml`): signing and the upload go through the App Store Connect API
key in the secrets `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY`, and the build number is the time
(`YYYYMMDD.HHMM` in UTC). The key has the Admin role: App Manager isn't let near cloud distribution
certificates, and without them there is no App Store profile.

## What not to do

- Don't change `DEVELOPMENT_TEAM`, `AEON_BUNDLE_ID`, `PRODUCT_BUNDLE_IDENTIFIER` or
  `CODE_SIGN_ENTITLEMENTS` in `ios/Aeon/Signing.xcconfig`, and don't put them back in the app
  target's settings in `project.pbxproj` (they would override the xcconfig): this is the owner's
  signing, and the bundle id is also the phone's pairings, cache and pushes. The notification
  service extension takes the bundle id `$(AEON_BUNDLE_ID).notifications` and its entitlements in
  its own target's settings; both take the version from the project's settings, as an extension's
  must be its app's. One's own signing goes in `Signing.local.xcconfig` (gitignored; the sample is
  `Signing.local.example.xcconfig`). The "Signing settings" step of the iOS workflow checks both,
  for both targets; the runner doesn't clean its folder between runs, so TestFlight removes
  `Signing.local.xcconfig` before archiving.
- Don't run the real Claude to check something: it spends the owner's limits and writes into their
  sessions. `scripts/fake-claude.py` is there for the protocol and the daemon.
- Don't press Stop or write into other people's sessions in the simulator: the app there is
  connected to a real Mac.
- The subscription's limits come only from the Claude CLI's own events (`rate_limit_event`), not
  from tokens and not from unofficial APIs.
- Don't touch Claude's sign-in data (the Keychain, `~/.claude/.credentials.json`, session tokens),
  don't call Anthropic's API, don't bundle `claude` into the apps, and don't start Claude's turns
  without a person: the project keeps to Anthropic's rules for third-party apps ("How Aeon treats
  Claude" in the README). There is no "Claude" and no Anthropic mark in names, icons or bundle ids.
- The code is under MIT or Apache-2.0, at your choice (`LICENSE-MIT`, `LICENSE-APACHE`): a new
  crate gets `license = "MIT OR Apache-2.0"`, a new dependency a license compatible with both (not
  GPL). The iOS core's crates and their licenses are in `ios/Aeon/Aeon/Settings/Licenses.json`
  (Settings › Licenses): `scripts/licenses.py` writes it from `Cargo.lock` and the texts the crates
  ship (a license with no text comes from `scripts/license-texts/`), and the "Licenses" step of the
  iOS workflow fails while the file lags behind `Cargo.lock`.
- Don't pass off `total_cost_usd` from `result` as a turn's price: it is the price of the whole
  session from its start at API rates (with `--resume` Claude Code continues the count from the
  `cost-state` record in the transcript). A subscription doesn't pay per turn: at the end of a turn
  the phone shows how far the turn moved the five-hour limit (`limitShare` in `TurnSummary`, from
  the turn's `rate_limit_event`), and dollars only to an account without limits.

## How changes reach the working installation

- `scripts/build-app.sh` builds only `dist/Aeon.app`. The copy that runs is in
  `/Applications/Aeon.app`: the daemon `aeond serve --exit-with-stdin` is its child process. A
  change to the daemon takes effect only once the copy from `dist` is in `/Applications` and the
  app restarted.
- The menu bar image is the template `mac/Resources/aeonTemplate.png` (and `@2x`): the menu bar
  paints its alpha itself, white or black. `build-app.sh` puts it in `Contents/Resources`, and the
  app takes it by name and draws the state over it: a dim helmet, the daemon is stopped; a dot, a
  phone is connected; on an error, a triangle in place of the helmet.
- `osascript -e 'quit app "Aeon"'` doesn't close it; `kill -TERM` of the `AeonMenu` process does,
  and the daemon goes with it. Then `open "/Applications/Aeon.app"`.
- Before a restart, check that the daemon has no `claude` children: runs started from the phone
  would be cut off. That the new daemon runs shows in its start time in `ps`.
- The `aeon` mod is installed from the folder marketplace at the repository's root and read
  straight from `plugin/` (`claude plugin update aeon@aeon` says as much: "read from its folder").
  A change to the mod takes effect in sessions started after it, or after `/reload-plugins`. A
  session that has loaded the plugin-authoring skill even once also loads
  `~/.claude/dev-mods/<session id>/`, and a mod of the same name there overrides the installed one,
  in that session only. Which mod talks to the daemon shows in the log: "desktop session opened …
  compacts=false" is a mod older than 0.2.0.
- The Linux server (`scripts/install-linux.sh`): a copy of the repository on the server, built
  there (`nice`, the server does other work too), the binaries in `/usr/local/bin`, the systemd
  service `aeond`. To update: send the files again and run the script, which rebuilds and restarts
  the service. The daemon tells its platform in the pairing link (`os` in `pair_uri`), and the phone
  keeps it in `PairedHost.os`: no field means a Mac. In the app's texts a server goes by its own
  name (`PairedHost.word`, "can't reach Annex"), and the daemon's place in its push words is `here()`
  in `daemon/src/push.rs` ("on the Mac" / "on the server"). "Nobody uses it" on a server is the time since the last input in its terminals
  (`/dev/pts`, `idle_time` in `daemon/src/push.rs`). The mod finds the daemon's home by
  `$.session.info().platform`.
- The owner's push relay (`https://push.aeon.annexflow.tech`, its host in `AEON_PUSH_RELAY_HOST`)
  runs on the Linux server in Docker: `/opt/aeon-push/compose.yaml`, the image built from the copy
  of the repository in `/home/aeon` (`push-relay/Dockerfile`), its home `/opt/aeon-push/data` (the
  APNs key, a copy of `aeond`'s from `/root/.config/aeond`, and `handle.key`: a new one voids every
  handle). Caddy serves it outside (the `caddy` container, `/opt/caddy/Caddyfile`, a site of its
  own with a certificate of its own: the `*.annexflow.tech` wildcard doesn't reach a second level;
  it sets `X-Real-IP` itself). To update: `git pull` in `/home/aeon`, then `docker compose up -d
  --build` in `/opt/aeon-push`. An app build with this host pushes only through daemons that know
  the push relay: before installing such a build, update `aeond` on every Mac and server, or the
  phone asks to update them.
- Syncing Claude Code between computers is the phone's business: the daemon only gives its list
  (`ClaudeInventory`: projects with a git remote and memory files, skills, mods with their
  marketplace source, `settings.json` without the mods' keys), reads and writes files
  (`daemon/src/claude_files.rs`, only `projects/<key>/memory/<file>` and `skills/<name>/…`, not
  `synced`) and installs mods through `claude plugin`. The plan is `ClaudeSyncPlan` in `AeonCore`
  (with tests), the screen `Settings/ClaudeSyncScreen.swift`, the choice for a pair
  `ClaudeSyncSetup`. The daemon takes a project's folder from its transcripts: the `cwd` that
  matches the folder's key (a session may have started in another folder and moved), and the
  remote from `.git/config` itself, without git; the last one known is in `claude-remotes.json` in
  the daemon's folder, for projects on a disk not mounted. On a Mac, clones without sessions aren't
  looked for: walking the home folder would ask for access to Documents.
- The phone app keeps transcript lines in SQLite (`Shared/LocalStore.swift`). If the daemon starts
  giving lines differently, raise `linesFormat`: the cache is dropped once.

Logs: the daemon, `~/Library/Logs/aeond.log`; the Claude desktop app,
`~/Library/Logs/Claude/main.log`.

## What to know about Claude on the Mac

- Sessions open in the Claude desktop app or a terminal are driven by the phone through the mod:
  messages, Stop and permissions go through `bridge.sock`. The daemon makes its own run (`claude -p
  --resume`) only for sessions open nowhere.
- Claude's questions (`AskUserQuestion`) and a plan to approve (`ExitPlanMode`) the desktop shows in
  a card of its own, and an answer to the `PermissionRequest` hook doesn't close it. The mod answers
  them earlier, in `tool.call`: answers to questions as the tool's result, "Revise" as a refusal. A
  plan can't be started from the phone: only the card on the Mac can leave plan mode.
- The `mcp__ccd_turn__*` tools are the desktop app's own interface, not steps of the work:
  `update_plan` keeps the task list (on the phone, the plan over the field and in the session's
  panel), `wrap_up` marks it done. They aren't shown in step groups. `wrap_up`'s question (`ask`,
  the recap `recap`, the buttons `actions`) the phone shows as a card over the field while nothing
  has been said in the session (`Session/NextStep.swift`): an answer button sends its label as a
  message, as on the Mac; the app's action buttons (`{"action": "commit"}`) exist only on the Mac.
- The phone counts how full the context is from the `usage` of the transcript's last answer, and
  the window's size isn't in the transcript (a model with a 1M window has the same name). That size,
  and the breakdown as in `/context`, come from the mod (`/v1/context` after every turn). "Compact
  context" is `$.session.compact()` in the mod, only between turns; a `/compact` typed on the phone
  the mod takes there too (it didn't run through `$.command.run`). A mod from a session opened before
  the update doesn't know the `compact` command: the phone shows the button by `compacts` in the
  session's state, which the daemon sets when the mod says `compacts: true` in its poll or has sent
  the context (context and compaction came to the mod in one commit). `wait_ms` in the poll has been
  there since the mod's first version and means nothing: the first mod takes `compact` for Stop.
  Otherwise the panel shows a hint in place of the button.
- A Mac session's mode, model and effort belong to the desktop: it starts the process with
  `--model`, `--effort`, `--permission-mode` and changes them over a channel of its own we can't
  reach. The mod reads them from the desktop (`$.mcp.call('ccd_session_mgmt', 'get_session',
  {session_id: 'self'})`, in a terminal only `$.session.model()`) and sends them to `/v1/settings`
  after a poll, a turn, a model change on the Mac, and every poll while a phone watches; the daemon
  answers `known: false` until it has seen the session's poll, and the mod repeats. The phone
  changes the mode with the same desktop tool (`set_session_permission_mode`), which from within the
  session only goes down (`plan` < `default` < `acceptEdits` < `auto` < `bypassPermissions`); up
  only through the card on the Mac, so such items are disabled in the phone's menu. Up is possible
  through an answer to a permission: "Allow All Edits" is `setMode acceptEdits` in
  `updated_permissions`, as "Yes, allow all edits" in Claude Code; the desktop follows the mode the
  process reports (`system/status`) and switches its menu itself. A session at the desktop can't
  change its own model and effort (`set_session_model` refuses "self"), so the mod substitutes them
  in every request of the main loop (`turn.step`), keeps the phone's choice in `$.state`
  (`plugin/types/index.d.ts`), and over the field on the Mac draws "📱 From the phone: …" with an
  "As in the Menu" button. The desktop's menu meanwhile shows its own, and a new process (Claude
  restarted) loses the substitution. A model with a window smaller than the current context won't
  take the request: the phone doesn't check that yet. An old mod takes any command it doesn't know
  for Stop, so the daemon sends `override` and `set_mode` only to sessions whose mod has sent its
  settings; a new mod skips what it doesn't know.
- The daemon gives the breakdown for any session, even without the mod: Claude Code writes its
  requests' system prompt and tools into the transcript (`api-request-shape`, at the start and after
  every change), the index remembers the last such line, and after the backlog the daemon sends its
  size in a `context_base` frame (`daemon/src/shape.rs`: characters / 2.8, checked against the cache
  of the first requests). If the mod has sent its own breakdown, the phone takes that.
- A daemon run outlives the stream it started on (`daemon/src/run.rs`): Claude talks to `Bridge`,
  and the phone's stream to the run through channels (`run::follow`). When the stream is gone (the
  app in the background, `resetConnections` on return), Claude goes on, its permissions wait for a
  client up to an hour (`UNATTENDED`), and for new ones, while nobody watches the session, the daemon
  sends a push. They wait only if the client said `rejoins: true` in `run`: an app older than
  `attach_run` won't come back, and, as before, gets an immediate refusal. After `caught_up` the
  phone takes the run over with `attach_run`: the daemon repeats the waiting permissions and closes
  the stream the run had; one client follows. Closing its side (`finish`) means "I write no more",
  not "gone": permissions are refused at once, as before. On the phone a lost run is `runLost` in
  `SessionModel`; the "Connection lost" line stays only for a daemon that doesn't know `attach_run`.
- Claude that left work in the background (`run_in_background`, background agents, a command moved
  to the background on timeout) doesn't exit after `result`: it waits for it and, when it ends,
  takes a turn itself. In stream-json that is `system` `task_started` and `task_notification` (one
  per task). The daemon tracks the tasks (`Bridge::tasks`), keeps stdin open while a client may come
  back, and on `attach_run` says whether a turn is under way (`in_turn` in `run_attached`) and
  repeats the live tasks. By them the phone doesn't close its stream after a turn (`runTasks` in
  `SessionModel`), shows "In the background: …" over the field, and a message goes into the same
  run. To a `run` in a session where a run is already under way, the daemon answers "already
  running": the phone then takes the run over with `attach_run` and writes there, and to an old
  daemon that can't, it explains the refusal. In `scripts/fake-claude.py` the message "background
  [seconds]" starts background work.
- A message from the phone during a turn waits on the daemon until the turn ends and goes as a turn
  of its own, one per turn: into a session on the Mac, the mod's queue (`take_deliverable` in
  `daemon/src/desktop.rs`; the mod's prompt waits for a free session anyway); into a daemon run,
  `Held` (`daemon/src/held.rs`), into `claude -p` after `result`. While it waits, the phone takes it
  back or changes it (`WithdrawMessage`, `EditMessage` by the phone's message id); once Claude Code
  has it, it can't be taken back. When the client goes, what was held still goes, and stdin closes
  after. Having given Claude what was held, the daemon run says so with a `message_sent` frame
  before the turn's `result`: the phone then doesn't close its side after that `result`
  (`turnFollows` in `SessionModel`), or the daemon would refuse the permissions in the message's
  turn itself. On the phone such a message is `UserMessage.State.waiting`: dashed, "After this turn
  · Edit · Cancel".
- Transcripts are `~/.claude/projects/<folder>/<session>.jsonl`. Records are written by block, and a
  record's time is when its block ended. Messages sent during a turn lie as an `attachment` with
  `queued_command`, not as `user`.
- A turn cut short by an error (a limit, sign-in, an API failure) ends with an `assistant` record
  with `isApiErrorMessage` and the error's kind in `error`; `system` with `api_error` is only the
  retries. The daemon's index gives it in the list as `last_error` until something is said after
  it. Once updated, the app asks the Mac again, once, for the sessions in its cache
  (`sessionsFormat` in `AppModel`): it doesn't otherwise ask for old pages of the list.
- Pinning in the desktop's sidebar is the `isStarred` field in its session file
  (`~/Library/Application Support/Claude/claude-code-sessions/<account>/<organization>/local_<id>.json`),
  and the transcript is `cliSessionId`. The order of the "Pinned" section is manual, `pinnedOrder`
  in `claude_desktop_config.json` (the section's sort setting doesn't affect it); pinned sessions
  not there go last. The daemon only reads all this (`daemon/src/sidebar.rs`): the desktop keeps the
  files in memory and would overwrite someone else's change. The desktop doesn't show archived
  pinned sessions, and neither does the phone.
- Notifications (`daemon/src/push.rs`): every 10 s the daemon looks at how long the Mac has had no
  input (`ioreg … HIDIdleTime`). Two minutes of that and a phone with a token (`set_push`) make the
  Mac "nobody uses it": to the mod every session is "watched", permissions, questions and plans are
  held for the phone (up to an hour, if the mod waits that long: a new mod says `wait_ms`, an old one
  waits 3 minutes), and for each one whose session nobody watches the daemon sends a push to APNs.
  When someone works on the Mac again, what is held with no phone watching goes to the Mac's window.
  The end of a turn (`PushTarget.finished`, a switch on the phone): in a session with the mod,
  `busy` going from `true` to `false` while nobody uses the Mac; in a daemon run, every `result`,
  always. If nobody watches the session, the daemon reads the transcript's tail after a second and a
  half (`daemon/src/ending.rs`): this turn's `wrap_up`, else Claude's last text, else the error; a
  stopped turn says nothing. Signing is the key `AuthKey_<key id>.p8` in the daemon's home (ES256
  through `ring`), and the team and bundle id come from the phone's request. The key is the owner's
  secret: don't put it in the repository, don't read it. The app needs the `aps-environment`
  entitlement (`Aeon.entitlements`) and a profile with pushes for `tech.annexflow.aeon`; without an
  account in Xcode, `-allowProvisioningUpdates` won't create it.
- The second way of pushes is the push relay `aeon-push` (`push-relay/`, the API and formats in
  `proto/src/push.rs`): for the App Store app, whose users have no APNs key. The phone registers
  its token with the relay for each Mac and gives the Mac in `PushTarget.relay` only a handle (the
  token and the Mac's id sealed with the relay's key) and its own key for that Mac. The Mac seals a
  push's words with that key (ChaCha20-Poly1305, `nonce | ciphertext | tag`, as
  `ChaChaPoly.SealedBox.combined`) and signs the request with its node key (`secret.key`); the relay
  checks the signature against the Mac id in the handle, writes placeholder words by `kind` itself
  and sets `mutable-content`, and the notification service extension on the phone opens the real
  words. The sealing test vector is `seals_as_cryptokit_opens` in `daemon/src/push.rs`, and the
  phone must open that very one (`PushRelayTests` in `AeonCore`). On a 410 from the relay the Mac
  forgets the address (`Store::forget_push`), as on "no such token" from APNs.
- The phone goes through the push relay only if its build has the relay's host:
  `AEON_PUSH_RELAY_HOST` in `Signing.xcconfig` (the host without `https://`: `//` is a comment in an
  xcconfig) → `AeonPushRelayHost` in `Info.plist` → `PushNotifications.relay`; without a host, all
  is as before, the token to every Mac. The handles (`PushRelayClient` in `AeonCore`) are kept in
  `UserDefaults` (`push.relayHandles`) with the token and the time, and taken anew for a Mac without
  one, on a new token and once a day; `forget(hostId:)` in `AppModel` and turning notifications off
  revoke them, and "Send a Test", getting "is gone", takes new ones at once (`renew`). The keys for
  the Macs are `PushKeys` in the `AeonPush` library (in the `AeonCore` package, without the Rust
  core, so that the extension takes it too) in the Keychain group `TEAMID.<AEON_BUNDLE_ID>.push`,
  shared with the extension (`keychain-access-groups` in both entitlements). In the app's list of
  groups its own comes first: the first group is where new items go, and `Keychain.swift` writes
  where it always has. The extension (`ios/Aeon/Notifications`, the `Notifications` target) puts in
  the opened words, the thread and `session` in `userInfo`, so that a tap opens the session; what it
  can't open it shows as the relay sent it. An old daemon can't read an address without `token` and
  closes the stream: the phone then says "Update Aeon on the Mac" (`expectDone` in `RemoteHost`).
- Slash commands for the menu in the field are listed by Claude Code itself: the mod sends
  `$.command.list()` (`/v1/commands`) at the session's start and after a turn if the list changed,
  and the daemon's runs, in the answer to `initialize` and on `commands_changed`. The daemon keeps
  each folder's last list in `commands.json` and gives it on `list_commands` without the built-in
  commands that on the Mac only open a panel or repeat the phone's settings (`MAC_ONLY` in
  `daemon/src/commands.rs`). From the phone a command goes as a plain message `/name args`: the mod
  runs it with `$.command.run`, and a headless run understands it itself. In the transcript a command
  is `<command-name>` with `<command-args>`; the phone shows it as a message, and its output
  (`<local-command-stdout>`) as a quiet line.
- The models for the phone's menu are the list Claude Code gives in its answer to `initialize`
  (`models`: effort levels, fast mode), the same as in its `/model` and in the desktop
  (`daemon/src/models.rs`). It has no default effort: `get_settings` gives that (`applied.effort`)
  after `set_model` on each model, with the owner's `/effort` for it. While there is no list or it is
  older than 6 hours, on `list_models` the daemon starts Claude just for these requests: no message,
  with `--no-session-persistence` and `disableAllHooks`, so the model isn't called and no session is
  written (about 10 s for 14 models). A daemon run with other models in its `initialize` makes the
  list old. The last list is in `models.json` (`FORMAT`: a list of an older format is asked again).
  A run takes effort with the `--effort` flag and fast mode with `--settings {"fastMode":true}`: in
  SDK runs Claude Code turns it on only that way.
- The phone keeps the Macs' lists in `Shared/ModelCatalog.swift`. A run's choice is `RunChoice`
  (`Shared/RunChoice.swift`): model, effort (none means the model's default, which then follows a
  new model), fast mode, thinking for a model without effort. It and the mode are remembered
  (`RunChoice.lastPicked`, `PermissionMode.lastPicked`); approving a plan while switching the mode is
  only for one's own session. The "Model & Effort" card (`Shared/RunSettingsCard.swift`) is drawn
  over the whole chat screen, not from the field: the field lives in a hosting controller of its own
  inside the SDK and can't draw past its edges. Where the chip and the field's top are, the card
  learns in window coordinates through UIKit (`WindowFrame`): SwiftUI's `.global` is its own hosting
  controller's space.
- The daemon lightens lines for the phone (`daemon/src/light.rs`): it drops images' bytes (keeping
  the size: `width`/`height` next to `omitted_bytes`), thinking signatures, the files in edits'
  results, and cuts long texts.
- The phone asks for an image with an `image` request (`daemon/src/images.rs`) when it shows it: by
  the transcript line and its number among the line's images (the message's blocks in order, inside
  a `tool_result` its own) or by the path of a file uploaded from the phone, only from the uploads
  folder. On the phone `TranscriptParser` counts the numbers by the same rule; change one, change
  both. The image cache is `Shared/Pictures.swift` (memory and Caches).

## The iOS app

- The chat is the `ios/AeonChat` package, and the app imports only it (`import AeonChat`). With
  `AEON_CHAT_SDK=1` when its manifest is read, it gives the closed `ForeskoChatSDK` (the official
  build: TestFlight, the "App (official chat)" step; the SDK can't be opened, and the README says
  so); without it, the open chat under the same names (`Sources/AeonChat/Open`). A new SDK call in
  the app needs the same in the open chat, or the "App (open chat)" step won't build. Both steps
  check from the build itself which chat went into it, and so does TestFlight; the SDK's pinned
  version is in the project's `Package.resolved`, which the open build leaves alone (the step puts
  the file back). In Xcode the SDK comes after `launchctl setenv AEON_CHAT_SDK 1` and a restart.
- In the SDK the history grows at the end, messages change in place, and a page of earlier ones may
  go in on top: the SDK (from 0.4.15) knows it by the last message being the same while the window's
  messages moved by the number added, and holds its place. So messages have stable ids
  (`line.number`), and loading earlier ones (`SessionModel.loadEarlier`) doesn't recreate the chat.
  One's own message is `.custom(...)` with a `Hashable` value, and its height is measured once per
  value. Everything that changes a row's height must be in that value. The SDK has no room under the
  last row: Claude's live state is the last message (`LiveStatus`).
- The mockups are in the Claude Design artifact "CC Remote" (it is still called that), page
  "Редизайн" (https://claude.ai/code/artifact/867bf919-ed13-42c0-b548-19c7ee8de14b). The colors are
  in `Design/Palette.swift`, their names those of the mockup's CSS variables (`--ink2` →
  `inkSecondary`, `--surfaceHi` → `surfaceRaised`).
- iOS 26 pitfalls:
  - `.background(Color)` inside a card with rounded corners rounds the child itself; use
    `.background(Rectangle().fill(...))`.
  - `scaleEffect` on a `List` clips it to the safe area: rows under the bottom bar disappear.
  - A menu opening upward reverses its items' order; keep `.menuOrder(.fixed)`.
- The chat lies in a drawer (`Sessions/SessionDrawer.swift`): the session list slides out on the
  left, and the open session's panel on the right (`Session/SessionPanel.swift`). Both sides are one
  `DrawerState` and one gesture.
- New `.swift` files join the project by themselves (synchronized groups: the app's `Aeon/`, the
  extension's `Notifications/`); no need to touch `project.pbxproj`.

## Style

- The interface speaks briefly and plainly: "Claude hasn't changed anything yet", not "No changes
  present". English is the development language of every text, and each has its Russian; a new text
  needs its Russian too. Comments and names in code are in English. Where the Russian lives:
  - the iOS app: `ios/Aeon/Aeon/Localizable.xcstrings` (and `InfoPlist.xcstrings` for Info.plist's
    texts), keys being the English literals with `%@`/`%lld` for what is interpolated; a `String`
    value goes through `String(localized:)`, and counts are plural variations, not glued words. The
    keys `push.decision`, `push.finished`, `push.test` are the push relay's placeholder words (its
    `loc-key`), used by name. The "Translations" step of the iOS workflow reads the strings the
    compiler extracted in both builds (`.stringsdata` in DerivedData) and fails on any without
    Russian in its catalog (`scripts/check-translations.py`);
  - `AeonCore` and `AeonChat`: their own catalogs in `Sources/*/Resources`, with
    `String(localized:bundle: .module)`;
  - the menu bar app: `mac/Resources/ru.lproj/Localizable.strings` (SwiftPM builds it, and
    `build-app.sh` copies the folder into the bundle);
  - the daemon's push words: `Words` in `daemon/src/push.rs`, English and Russian, picked by the
    phone's `PushTarget.language`; the mod's words on the Mac's screen: `say()` in
    `plugin/hooks/register.tsx`, by the session's locale. What the mod says to Claude is English.
- A comment explains in full sentences why the code is as it is; it doesn't retell what it does.
- Check new features in the simulator (iPhone 17 Pro) on real data, and remove temporary demo
  flags after checking.
