# AGENTS.md

Notes for agents working in this repository. What aeon is, how it is built and how to use it is in
[README.md](README.md); every request, endpoint and file format is in [llms.txt](llms.txt); here is
what you need to change the code without breaking a working installation.

## Skills

Procedures are skills in `.agents/skills/` (Claude Code finds them through the `.claude` link to
`.agents`). Use the one that matches before you act:

- `check`: what to run for a change before saying "done", committing or opening a pull request;
- `commit`: commit messages, in Conventional Commits;
- `pr`: pull requests;
- `style`: code, comments, tests, and where each text's translations go;
- `prose`: README, AGENTS and the skills;
- `release`: getting a change to the owner's Mac, the Linux server, the push relay and TestFlight.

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
| `ios/Aeon/` | the apps (SwiftUI): the iPhone's own code in `Aeon/` (iOS 26), the Mac's in `AeonMac/` (macOS 26), what both compile in `Common/` | Swift |
| `ios/Aeon/Notifications/` | the notification service extension: opens the push relay's pushes | Swift |
| `ios/AeonChat/` | the chat: the open one, or the closed ForeskoChatSDK with `AEON_CHAT_SDK=1` | Swift |
| `mac/` | Aeon, the menu bar app; it runs the daemon | Swift |
| `plugin/` | the `aeon` mod for Claude Code: sessions open on the Mac | TypeScript |
| `dsh-plugin/` | `aeon-dsh`, the plugin for DeepSeek Harness: its sessions served to the daemon | TypeScript |
| `agy-plugin/` | `aeon-agy`, the plugin for Antigravity Desktop App: its sessions served to the daemon | TypeScript |
| `scripts/` | building the iOS core and the Mac app, a stand-in for Claude | bash, Python |
| `site/` | `aeon.annexflow.tech`: the landing page and the privacy policy for the App Store | HTML |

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
new ones. The agent host protocol (`proto/src/host.rs`) has a second copy in
`dsh-plugin/src/protocol.ts`, held to the Rust types by the plugin's golden files
(`proto/tests/agent_host_fixtures.rs`).

## What not to do

- Don't change `DEVELOPMENT_TEAM`, `AEON_BUNDLE_ID`, `PRODUCT_BUNDLE_IDENTIFIER` or
  `CODE_SIGN_ENTITLEMENTS` in `ios/Aeon/Signing.xcconfig`, and don't put them back in the app
  target's settings in `project.pbxproj` (they would override the xcconfig): this is the owner's
  signing, and the bundle id is also the phone's pairings, cache and pushes. The notification
  service extension takes the bundle id `$(AEON_BUNDLE_ID).notifications` and its entitlements in
  its own target's settings; both take the version from the project's settings, as an extension's
  must be its app's. The Mac app (`AeonMac`) takes the app's bundle id and team from the xcconfig
  and its own entitlements (`AeonMac.entitlements`) in its target's settings. One's own signing
  goes in `Signing.local.xcconfig` (gitignored; the sample is `Signing.local.example.xcconfig`).
  The "Signing settings" step of the iOS workflow checks both, for every target.
- Don't change what leaves the devices (a new server or SDK, analytics, what the push relay keeps
  or logs, a new permission on the phone) without the privacy policy: `site/privacy/index.html`
  and every translation of it (`site/<language>/privacy/index.html`), with a new date, and
  "Privacy" in the README. App Review holds the app to what the policy says.
- Don't touch DeepSeek Harness's own home (`~/.dsh`: its sign-in, keys, sessions), don't call
  DeepSeek's API, and don't start a turn on a real model to check something: a DSH host of one's
  own does ("What to know about DeepSeek Harness"). DSH is named in text, without its mark.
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
- Don't add an interface text without its translations into every language the app speaks (the
  privacy policy's): the `style` skill says which and where, and the iOS workflow fails without
  them.
- Don't pass off `total_cost_usd` from `result` as a turn's price: it is the price of the whole
  session from its start at API rates (with `--resume` Claude Code continues the count from the
  `cost-state` record in the transcript). A subscription doesn't pay per turn: at the end of a turn
  the phone shows how far the turn moved the five-hour limit (`limit_share` in the run's
  `turn_ended`, which the daemon measures from the turn's `rate_limit_event`s: `TurnShare` in
  `daemon/src/limits.rs`), and dollars only to an account without limits.

## What to know about Claude on the Mac

- Sessions open in the Claude desktop app or a terminal are driven by the phone through the mod:
  messages, Stop and permissions go through `bridge.sock`. The daemon makes its own run (`claude -p
  --resume`) only for sessions open nowhere.
- One mod serves every Claude Code on the machine: the desktop's own, often newer, and the
  terminal's. An engine refuses the whole module if it hooks an event that engine doesn't have, and
  the mod hooks `session.load` and `session.state`: it needs Claude Code 2.1.333 or later
  (`engines` in `plugin/.claude-plugin/plugin.json`), and an older one installs the last version
  that fits it, tagged `aeon--v<version>` (the `release` skill). Newer things it reaches by calls
  that fail quietly. Check it with both `claude plugin validate plugin` and the desktop's bundled
  `claude` (`~/Library/Application Support/Claude/claude-code/<version>/…/claude`), and run its
  tests with `claude plugin test plugin`. Claude Code ends a mod's `$.http.fetch` after 30 s: a
  permission waits for the phone a 20 s request at a time (`hold_ms`, then `resume` of the
  `pending` id), and the daemon keeps it between them.
- Claude's questions (`AskUserQuestion`) and a plan to approve (`ExitPlanMode`) the desktop shows in
  a card of its own, and an answer to the `PermissionRequest` hook doesn't close it. The mod answers
  them earlier, in `tool.call`: answers to questions as the tool's result, "Revise" as a refusal. A
  plan can't be started from the phone: only the card on the Mac can leave plan mode
  ([docs/limits.md](docs/limits.md) says why).
- A decision reaches the apps with `ask`: what it is (a permission, questions, a plan) and the
  replies its agent takes (`Offer` in `proto/src/decision.rs`). The apps offer only those and
  answer any decision with `reply`; the daemon's Claude adapter
  (`daemon/src/agents/claude/decision.rs`) checks the reply and puts it in Claude Code's terms:
  answers into the call's `updated_input`, "Allow All Edits" and a plan's mode into
  `updated_permissions`. What Claude reads of a refusal the phone writes, in the person's
  language.
- The `mcp__ccd_turn__*` tools are the desktop app's own interface, not steps of the work:
  `update_plan` keeps the task list (on the phone, the plan over the field and in the session's
  panel), `wrap_up` marks it done. They aren't shown in step groups. `wrap_up`'s question (`ask`,
  the recap `recap`, the buttons `actions`) the phone shows as the chat's last row, after Claude's
  last words, once the turn is over and while nothing has been said in the session
  (`Session/NextStep.swift`): an answer button sends its label as a message, as on the Mac; the app's action buttons (`{"action": "commit"}`) exist only on the Mac.
- The phone counts how full the context is from the `usage` of the transcript's last answer, and
  the window's size isn't in the transcript (a model with a 1M window has the same name). That size,
  and the breakdown as in `/context`, come from the mod (`/v1/context` after every turn), with where
  Claude compacts by itself (`compact_at`), which the panel marks on the bar and warns near. "Compact
  context" is `$.session.compact()` in the mod, only between turns; a `/compact` typed on the phone
  the mod takes there too (it didn't run through `$.command.run`). A session nobody is at the
  prompt of (`isInteractive` false: the desktop app runs its sessions through the SDK) has no such
  call, and the engine refuses it: there the mod runs the `compact` command (`$.command.run`), a
  turn of its own, and a mod loaded after the session started does so once refused. A mod from a session opened before
  the update doesn't know the `compact` command: the phone shows the button by `compacts` in the
  session's state, which the daemon sets when the mod says `compacts: true` in its poll or has sent
  the context (context and compaction came to the mod in one commit). `wait_ms` in the poll has been
  there since the mod's first version and means nothing: the first mod takes `compact` for Stop.
  Otherwise the panel shows a hint in place of the button.
- A compaction takes a minute or two, and the transcript says nothing until it ends. The phone
  shows it as the chat's last row, "Compacting the conversation", as the desktop does: for a
  session on the Mac by `compacting_since` in its state, which the mod's `session.compact` hook
  sets (`compact_start`, `compact_end`, whatever started it); in a daemon run by Claude's own
  `system` `status` `compacting`, which the run tells as `compacting` (`SessionModel.compactingSince`). A mod from a session opened
  before the update doesn't tell, and the phone shows "Thinking" meanwhile.
- A Mac session's mode, model and effort belong to the desktop: it starts the process with
  `--model`, `--effort`, `--permission-mode` and changes them over a channel of its own we can't
  reach. The mod reads them from the desktop (`$.mcp.call('ccd_session_mgmt', 'get_session',
  {session_id: 'self'})`, in a terminal only `$.session.model()`) and sends them to `/v1/settings`
  after a poll, a turn, a model change on the Mac, and every poll while a phone watches; the daemon
  answers `known: false` until it has seen the session's poll, and the mod repeats. The phone
  changes the mode with the same desktop tool (`set_session_permission_mode`), which from within the
  session only goes down (`plan` < `default` < `acceptEdits` < `auto` < `bypassPermissions`); up
  only through the card on the Mac, so such items are disabled in the phone's menu. That order and
  rule are Claude's entry in the agents' catalog (`daemon/src/agents/claude/info.rs`: each mode's
  `rank`, `raises_open: false`), which the apps get with `list_agents` and go by
  (`AgentInfo.canMoveOpen`). Up is possible
  through an answer to a permission: "Allow All Edits" is `setMode acceptEdits` in
  `updated_permissions`, as "Yes, allow all edits" in Claude Code, and "Allow and Use Auto"
  (`allow_always` with the scope `auto`, offered on any call's permission in a session below Auto)
  is `setMode auto`, which Claude Code takes unless `disableAutoMode` is set; the desktop follows
  the mode the process reports (`system/status`) and switches its menu itself. A session at the desktop can't
  change its own model and effort (`set_session_model` refuses "self"), so the mod substitutes them
  in every request of the main loop (`turn.step`), keeps the phone's choice in `$.state`
  (`plugin/types/index.d.ts`), and over the field on the Mac draws "📱 From the phone: …" with an
  "As in the Menu" button. The desktop's menu meanwhile shows its own. The choice is kept with the
  conversation (`lasts: "transcript"`), so a resumed session keeps it. A model with a window smaller than the current context won't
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
  repeats the live tasks (`tasks` in the run's events). By them the phone doesn't close its stream
  after a turn (`runTasks` in `SessionModel`), shows "In the background: …" over the field, and a message goes into the same
  run. To a `run` in a session where a run is already under way, the daemon answers "already
  running": the phone then takes the run over with `attach_run` and writes there, and to an old
  daemon that can't, it explains the refusal. A session resumed after its process died with a task
  still running (`aeond` restarted, the process killed) begins with Claude Code recording the task
  as stopped and giving a `result` for a turn it never took: `origin.kind` `task-notification`,
  `num_turns` 0. The daemon leaves it out (`ends_no_turn` in `daemon/src/run.rs`), or the phone
  would take it for the end of its message's turn and close its side. In `scripts/fake-claude.py`
  the message "background [seconds]" starts background work, and one that starts with "orphaned"
  begins with such a `result`.
- A message from the phone during a turn waits on the daemon until the turn ends and goes as a turn
  of its own, one per turn: into a session on the Mac, the mod's queue (`take_deliverable` in
  `daemon/src/desktop.rs`; the mod's prompt waits for a free session anyway); into a daemon run,
  `Held` (`daemon/src/held.rs`), into `claude -p` after `result`. While it waits, the phone takes it
  back or changes it (`WithdrawMessage`, `EditMessage` by the phone's message id); once Claude Code
  has it, it can't be taken back. When the client goes, what was held still goes, and stdin closes
  after. Having given Claude what was held, the daemon run says so with a `message_sent` frame
  before the turn's end (`turn_ended`): the phone then doesn't close its side after that end
  (`turnFollows` in `SessionModel`), or the daemon would refuse the permissions in the message's
  turn itself. On the phone such a message is `UserMessage.State.waiting`: dashed, "After this turn
  · Edit · Unsend". In a session on the Mac whose mod `steers` (Claude Code 2.1.333 or later) it
  also has "Send Now": `send_message_now`, and the mod submits it with `wait: false`, into the turn
  under way after the tool calls running, as words typed on the Mac while Claude works; until the
  transcript has it, the phone says Claude reads it after the current step (`State.steering`).
  The daemon lists what it holds for a session open with a mod, waiting or taken into the turn
  until the turn ends, in `desktop_state` (`messages`), so a client that opens the session anew,
  or another device, shows them too (`SessionModel.showHeld`). The chat shows the phone's messages
  on their way to Claude (sending, queued, waiting, sent now, sent) last, above only the live row,
  where they will be once Claude has them
  (`TranscriptState.shownMessages`); the model keeps them where they were written until the
  transcript has them (`settle`), or until they are canceled or fail, when they stay where shown.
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
  and the transcript is `cliSessionId`. The "Pinned" section sorts as its menu says, by
  `sortBy` and `ascending` of the `pinned` section in `dframe-code-sections`, under the key
  `<account>/<organization>`, of `claude_desktop_config.json`: by default the last activity
  (`lastActivityAt`), newest first. Under a pinned session it shows the sessions started from it
  (`spawnedFrom`), sorted the same way, without side chats (`btw`) unless the section shows them;
  the phone gets these with `pinned_under` and indents them. A desktop without those sections
  keeps the order as dragged, `pinnedOrder`. The daemon only reads all this
  (`daemon/src/sidebar.rs`): the desktop keeps the files in memory and would overwrite someone
  else's change. The desktop doesn't show archived pinned sessions, and neither does the phone.
  Pin and Unpin from the phone (a row's menu, `PinButton`) go through the desktop itself: the
  daemon gives `pin` to the mod of the session when it is open in the desktop (`self`), else of
  any session open there, by the session's `local_…` id, and the mod calls the desktop's
  `ccd_sidebar` `set_pinned`. With no session open in the desktop, nothing can pin. Only a mod
  that polls with `pins: true` gets `pin`: an older one would take it for Stop. A session shown
  under a pinned one isn't pinned itself (`pinned_under`): its menu says Pin.
- The desktop lists no transcript of a headless run (`entrypoint` `sdk-cli`), so a session a
  client starts (`run` without `session_id`) isn't in its sidebar by itself. Once the Claude of
  that first run exits, the daemon opens the desktop's own link `claude://resume?session=<id>`
  with `open -g`, only while the app runs (`Sidebar::take_in`): the app imports the transcript as
  a session of its own, on the same file, opens it and comes to the front (its own handler of the
  link focuses the window, `-g` or not); it starts no Claude there until a message is sent in it.
  The session's mode there is the `permissionMode` of the last message in the transcript's last
  256 KB, and the app's default, "Ask", when a longer turn followed that message: a session
  started in Auto mostly comes out asking, and the link takes nothing but `session`. Getting Auto
  back from the phone is the "Allow and Use Auto" answer to a permission.
  Not earlier: the app won't import while a process is in a turn there, and a process it started
  beside the daemon's would fork the history. Its other links don't fit: `claude://code/new` only
  fills in a draft, and the desktop's `start_session` would tie the session to the one whose mod
  asked, which the desktop then wakes for a turn when the new one ends its own.
- Where decisions of mod sessions go is the route a device picked (`DecisionRoute`, Settings ›
  Where to Answer, `decisions.json`): to a phone while it watches the session (the default), to
  the phones first with a push, or only to the Mac (`State::reachable` in `daemon/src/desktop.rs`).
  A subscription that ends without `watch: false` (the app went to the background, the connection
  dropped) still counts for 30 s (`LINGER`), so a phone back by then finds its card; the Mac app's
  window turning away says `watch: false` and leaves the decision to Claude's window at once. Once
  the mod has let the desktop raise its own card, no phone can answer a permission or a plan there,
  and the phone, after subscribing again, puts away the cards the Mac doesn't repeat
  (`SessionModel.confirmDesktopPrompts`). Claude's questions the mod puts to the
  phones beside the card (`askBeside` in the mod, `beside` in `/v1/permission`), whatever the
  route, without a push: a phone that opens the session answers them there, the first answer
  counts, and the engine takes down the card of a call a hook above it settled. Answered at the
  Mac, the mod says `settled` and the phones' card goes, and over the Mac's card the mod writes
  that the phone can answer too. Questions from a mod without this the phone shows with "Answer on
  Mac" (`ToolCall.waitsElsewhere`). What the session waits on at the Mac's own window (a permission,
  a dialog) the engine tells the mod with `session.state`, which it passes on while a turn runs
  (`waiting_for`); the phone says "Waiting for you on Mac" and lists the session as needing you.
- Notifications (`daemon/src/push.rs`): every 10 s the daemon looks at how long the Mac has had no
  input (`ioreg … HIDIdleTime`). Two minutes of that and a phone that can get pushes (`set_push`
  with a relay address, or a token and the key here: `Pusher::ready`) make the Mac "nobody uses
  it": to the mod every session is "watched", permissions, questions and plans are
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
  closes the stream: the phone then says "Update Aeon on the Mac or aeond on the server"
  (`RemoteError.outdated`).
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
  list old. The last list is in `models.json` (`FORMAT`: a list of an older format is asked again);
  until there is one, the daemon gives the aliases Claude Code always takes (`default`, `opus`,
  `sonnet`, `haiku`). The daemon marks the model a run without `model` gets (`is_default`) and the
  ones the menu keeps under "More models" (`more`: full `claude-…` ids), so the apps don't read
  Claude's names.
  A run takes effort with the `--effort` flag and fast mode with `--settings {"fastMode":true}`: in
  SDK runs Claude Code turns it on only that way.
- The phone keeps each Mac's lists by agent: the agents and their modes in
  `Shared/AgentCatalog.swift`, models in `Shared/ModelCatalog.swift`, slash commands in
  `Shared/SlashCommands.swift`. A mode is the agent's id for it, named in the app's words by its
  `kind` (`Shared/PermissionModePicker.swift`). A run's choice is `RunChoice`
  (`Shared/RunChoice.swift`): model, effort (none means the model's default, which then follows a
  new model), fast mode, thinking for a model without effort. It and the mode are remembered
  (`RunChoice.lastPicked`, `AgentMode.lastPicked`: a session of an agent that doesn't offer the mode
  starts in its mode that asks first); approving a plan while switching the mode is
  only for one's own session. The "Model & Effort" card (`Shared/RunSettingsCard.swift`) is drawn
  over the whole chat screen, not from the field: the field lives in a hosting controller of its own
  inside the SDK and can't draw past its edges. Where the chip and the field's top are, the card
  learns in window coordinates through UIKit (`WindowFrame`): SwiftUI's `.global` is its own hosting
  controller's space.
- The apps don't read Claude's transcripts: the daemon turns each line into a record of the
  timeline (`daemon/src/agents/claude.rs`, the types in `proto/src/timeline.rs`, "The timeline" in
  `llms.txt`), and the apps draw records (`TranscriptState`), what a call is and does from its
  `Tool` (`ToolTraits` in `AeonCore`, the words in `Shared/ToolSummary.swift`). A change in how
  Claude Code writes something goes in the adapter; `TimelineParityTests` hold its reading to the
  apps' reading from before (`Legacy/` in the tests): run it on real sessions after such a change.
  Nor do they read a daemon run's stream-json: the run tells them its events (`run_event`, the
  types in `proto/src/run.rs`), which the adapter reads (`daemon/src/agents/claude/events.rs`)
  and the run completes with what Claude doesn't say (a stop, the turn's share of the limit).
  An app that doesn't ask for the timeline gets lines lightened (`daemon/src/light.rs`): images
  without their bytes (keeping the size: `width`/`height` next to `omitted_bytes`), thinking
  signatures, the files in edits' results, long texts cut. A line too big to go whole is read
  that way for a record too.
- The phone asks for an image with an `image` request (`daemon/src/images.rs`) when it shows it: by
  the transcript line and its number among the line's images (the message's blocks in order, inside
  a `tool_result` its own) or by the path of a file uploaded from the phone, only from the uploads
  folder. The adapter numbers a record's pictures by the same rule; change one, change both. The
  image cache is `Shared/Pictures.swift` (memory and Caches).
- Files Claude gives the person (`SendUserFile`) aren't in the transcript: the call's result
  names them (`attachments` in `toolUseResult`: the path, the size, whether it is a picture). The
  adapter gives the pictures among them as the result's pictures, numbered after the line's own
  and each with its `path`, and the other files by path (`images::given_files`, one rule for the
  record and for `image`); the daemon reads a picture from that path when a phone asks, so one
  cleared from a temporary folder since no longer loads. The apps show the call as a message of
  its own (`ToolTraits.Lone.files`, `Session/GivenFilesView.swift`): Claude's caption, the
  pictures whole (`PictureGrid`), the other files by name, which stay on the Mac. The viewer
  pages through the pictures a picture came with (`SessionModel.show`).

## What to know about Codex

- Codex is opt-in. The daemon's [adapter](daemon/src/agents/codex.rs) speaks App Server to
  Codex and the agent host protocol to `Hosted`. Read saved threads with `thread/turns/list`.
  A private App Server must not take the writer lock just because a person opens the history.
- On a private server, match the plugin's [control hooks](daemon/src/agents/codex/control.rs)
  to the external turn id. Keep a message in Codex's queue until a matching hook picks it up.
  A Stop request can deny later tools. Only the writer can report the turn as finished.
- Use [scripts/fake-codex.py](scripts/fake-codex.py) for the daemon tests. For an App Server
  check use a scratch `HOME`, `CODEX_HOME` and `AEON_HOME` and a local fake model. Keep the
  owner's sign-in, sessions, running server and model quota out of tests.

## What to know about DeepSeek Harness

- DeepSeek Harness (`com.deepseek.dsh`) keeps its sessions in a host process, which its app
  starts. The `aeon-dsh` plugin (`dsh-plugin/`) runs in that host and is DSH's adapter: it turns
  DSH's events into the timeline's records, its approvals and questions into decisions, its models
  and permission presets into the catalogs, and the daemon's requests into DSH's calls. It talks
  to the daemon over `agents.sock` (`proto/src/host.rs`, `daemon/src/agents/hosted.rs`); the daemon
  reads no DSH format. To the apps a DSH session is one open on the Mac, of another agent
  (`SessionInfo.agent`): driven with `desktop` actions, started with `start`.
- A decision goes to the phones and to DSH's window at once (`beside`): the plugin's listeners
  are first in DSH's `approval/request` and `user-questions/request` waterfalls and hand the
  request on to the window. The first answer counts: a phone's aborts the window's dispatch, which
  closes its card; the window's sends `settled`, and the phones' card goes. The apps don't get
  `beside`: every agent but the first decides beside (`SessionModel.decidesBeside`), and its cards
  say the request is open in the agent's window too. "Decide on Mac" (on the Mac, "Decide in
  DeepSeek Harness") is `Pass`, which leaves the card to DSH's window, and the bar over the field
  says the answer is there while the call runs (`waitsInAgentWindow`). A DSH plan starts from the
  phone too.
- Modes are DSH's permission presets, titled as DSH's window titles them (`presetTitle` in
  `catalog.ts`), and the apps show those titles and descriptions: their own words are only for
  Claude Code's modes (`AgentInfo.name(of:)` in `PermissionModePicker.swift`). DSH changes a preset by running the `/permission` command, so the change shows in
  the session's history, as in DSH. A preset can be raised from the phone (`raises_open`). DSH's
  plan mode isn't a preset, and the phone doesn't show it.
- DSH's sessions run in its workspaces, which it keeps a registry of: the plugin says so with
  `workspaces` in `AgentInfo`, and the apps call a DSH session's folder its workspace.
- Models are DSH's catalog: `provider/model` values, and an entry for the default that names the
  model it stands for (`resolved_model`), as Claude's `default` does. DSH's efforts go from `off`
  and `minimal` up to Claude Code's `max`; `Effort` in `RunChoice.swift` ranks the first two under
  Claude Code's levels. A DSH model without efforts has no thinking switch.
- A new DSH session is `blank` and unlisted until its first turn starts; the plugin lists the
  sessions again then. A session's queued messages, Stop, compaction and Send Now are DSH's own
  (`sessionController`).
- With DSH closed, the list shows its sessions from `hosts/dsh.json`, and a phone that opens one
  has the daemon open DSH's app hidden (`Launch::MacApp`). A message to such a session goes as a
  `desktop` action too, which opens DSH: the phone never starts `claude -p` for another agent's
  session, and its composer has no run settings then.
- DSH adds plugins to its app's profile only through the CLI it carries and only while it is
  closed. The Aeon menu offers it (`HarnessPlugin.swift`) with the plugin Aeon.app carries, which
  `build-app.sh` builds with `tsc`; `scripts/install-dsh-plugin.sh` adds the repository's. DSH
  loads a plugin's new code only when it starts.
- Trying it: a DSH host of one's own, never the owner's DSH or its `~/.dsh`. The app's CLI
  (`<DSH app>/Contents/Resources/runtime/cli/bin/dsh`) with `DSH_HOME` and `HOME` in a scratch
  folder, `DSH_TELEMETRY_DISABLED=1`, `--profile web` with a patch whose only model is a local
  fake OpenAI-compatible server and with the plugin inserted, `--no-open --host 127.0.0.1 --port
  <port>`, and `AEON_HOME` pointing at a daemon of one's own. The plugin's tests run against a
  fake DSH (`dsh-plugin/test/fakes.ts`): `node --test dsh-plugin/test/`.

## The menu bar app

- The menu bar image is the template `mac/Resources/aeonTemplate.png` (and `@2x`): the menu bar
  paints its alpha itself, white or black. `build-app.sh` puts it in `Contents/Resources`, and the
  app takes it by name and draws the state over it: a dim helmet, the daemon is stopped; a dot, a
  phone is connected; on an error, a triangle in place of the helmet.
- With DeepSeek Harness on the Mac, the menu offers to add the `aeon-dsh` plugin to it, or to
  update it (`HarnessPlugin.swift`): from a copy in the daemon's home, as DSH's profile keeps the
  path it added a plugin from.
- The logs: the daemon's is `~/Library/Logs/aeond.log`, the Claude desktop app's
  `~/Library/Logs/Claude/main.log`.
- It pairs the Aeon app on this Mac without a QR code (`LocalPairing.swift`, the `aeon-host://`
  scheme): the token goes only to the app it found by bundle id and whose signature it checked,
  never to a link opened by its scheme, which any app may claim. The device it pairs is `local` in
  `devices.json`: "this Mac" in the Devices menu, and no dot on the helmet.

## The Mac app

- `ios/Aeon/AeonMac/` is the client on the Mac; the models, the chat's rows, the cards and the
  composer are the iPhone's (`ios/Aeon/Common/`). Its window (`Window/MainWindow.swift`) is a
  sidebar of sessions, the session (`Session/SessionPane.swift`: its own transcript column, the
  shared `SessionComposer`, the session panel or the changes in the inspector) and ⌘K
  (`Window/SearchPalette.swift`, the daemon's `search`).
- A window watches its session only while it is in front (`SessionModel.watches`, `subscribe`'s
  `watch`): otherwise it would take decisions away from Claude's own window on the same Mac.
- With no window open it lives in the menu bar (`App/MacApp.swift`): it follows the shown Mac's
  list and its decisions (`watch_sessions` with `decisions`), and `App/Notifier.swift` posts a
  notification with Allow and Deny for a plain permission while the app isn't in front. What
  waits in the Mac's run that another device follows shows in the session too
  (`SessionModel.adopt`) and is answered through `run_input`.
- "This Mac" pairs through the menu bar Aeon (`Pairing/MacPairingView.swift`, `ThisMac`, the
  `aeon-host://` handshake in "The menu bar app"); a link `aeon://session?host=…&id=…` opens a
  session. Another computer's QR code comes through the camera (`Pairing/QRCameraSheet.swift`):
  VisionKit's scanner, which the iPhone uses, is iOS only, so the frames go to Vision.
- Several requests waiting in a session lie in a stack over the field (`MacPromptStack` in
  `SessionComposer.swift`); "Allow All" (⌥↩) answers the plain ones, not Claude's questions and
  plans. In `scripts/fake-claude.py` the message "agents [count]" asks that many at once.
- Without the owner's signing it runs only ad hoc and without its keychain group: it pairs anew at
  every launch then. It is tried against a daemon of its own (the `check` skill).

## The daemon on a Linux server

- The daemon also runs on Linux (`scripts/install-linux.sh`, the systemd service `aeond`). It tells
  its platform in the pairing link (`os` in `pair_uri`), and the phone keeps it in
  `PairedHost.os`: no field means a Mac.
- In the app's texts a server goes by its own name (`PairedHost.word`, "can't reach Annex"), and
  a push that names the computer has a phrase for each (`Phrase::SignedOutMac` /
  `Phrase::SignedOutServer` in `daemon/src/push/words.rs`).
- "Nobody uses it" on a server is the time since the last input in its terminals (`/dev/pts`,
  `idle_time` in `daemon/src/push.rs`).
- The mod finds the daemon's home by `$.session.info().platform`.

## Syncing Claude Code between computers

It is the phone's business: the daemon only gives its list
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
- The mockups are in the owner's Claude Design artifact "CC Remote" (it is still called that; it
  isn't public), page "Редизайн" (https://claude.ai/code/artifact/867bf919-ed13-42c0-b548-19c7ee8de14b). The colors are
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
- Each agent has its colors (`AgentStyle` in `Shared/AgentTag.swift`: Claude Code terracotta, DSH
  teal; the accent's blue stays on what acts). A square marks the agent, a circle a state. Tags and
  tabs name the product (`AgentInfo.product`: Claude Code), the texts the agent (Claude). Where a
  Mac serves several agents, the computer's chip has a segment per agent (`AgentInfo.short`), and
  the picked one (`AppModel.shownAgent`, kept per Mac) is both the list's and a new session's: on
  the iPhone the drawer and the new session show the same chip (`Sessions/ComputerChip.swift`), on
  the Mac the sidebar's. Another agent's segment has a dot while its sessions need you. Each agent's
  list, and a new session's places, is a page of its own (`Shared/AgentPager.swift`): the pages
  slide as the agent changes, each keeping its scroll, under the chip, the field and the buttons,
  which stay; Claude Code's limit leaves with its page, and the field's mode and model come in from
  the side of the agent's chip (`AgentSide`). There is no swipe between agents, and under Reduce
  Motion the pages cross-fade. The list's sections are Needs You, Pinned, then the folders: a
  working session stays in its folder with its dot, a pinned one stays pinned whatever its state.
  The chat's title is the agent's tag and `computer · folder`; the branch is in the session panel's
  first card. Claude Code writes the branch into its transcript; another agent's records carry none,
  so the daemon reads its folder's (`daemon/src/git.rs`) into the list, and the open session follows
  the list (`SessionModel.listedBranch`).
- The connections are the Rust core's (`mobile/src/lib.rs`): one per computer, shared by its
  requests. A process that slept (iOS suspended the app, the Mac was asleep) holds connections the
  daemon gave up on after 30 s of silence, and a request written into one is lost. The core sees the
  sleep itself, as a gap of `NAP` or more between its beats on a clock that runs through sleep and
  that nobody sets (`now`), and closes the connections dialed before it before a request takes one:
  the first request after a return dials anew, whenever it comes. `resetConnections`, which the apps
  call on returning (`AppModel.resume`), closes only those too, never a connection dialed since the
  sleep. A Mac also runs a hidden app's timers late (App Nap): there a gap shorter than the daemon's
  30 s counts once the app says it woke. A doc comment of an exported function is part of its uniffi
  checksum: after changing one, `Sources/AeonFFI/aeon_mobile.swift` is written anew
  (`scripts/build-ios-core.sh`), or the app stops at launch on a mismatch.
- After a sleep of `GONE` (30 s) or longer the core dials from a new iroh endpoint, as after a
  launch (`RemoteClient::endpoint`). iroh doesn't notice that an iPhone slept: its timers stood
  still, and `Endpoint::network_change`, which `networkChanged` calls, does nothing while the
  interfaces are the same. Back, it goes on with the sockets and its own addresses from before
  until its timer looks at the network again, up to half a minute later, and until then a Mac
  behind a router is reached only through the relay. The old endpoint is dropped, not closed:
  closing waits seconds for computers that gave up on it, and of two endpoints with the phone's
  key the relay gives the phone's traffic to the one that connected last.
- What doesn't go straight between the phone and the computer goes through n0's public relays
  (`presets::N0`), which pass a connection a hundred kilobytes a second at best, and say so once
  for each of the daemon's connections to a relay: `The relay is rate-limiting this endpoint` in
  `aeond.log`. A new connection starts on the relay until iroh finds a direct path, so what the
  app asks for at once on returning (the list, the open session's backlog) is slow until then.
- The phone app keeps the transcript's records in SQLite (`Shared/LocalStore.swift`), as the frames
  they came in. If the daemon starts giving records differently, raise `linesFormat`: the lines
  are dropped once. Beside them it keeps
  the ends of the turns it ran (`TurnEnd`), which the transcript doesn't have, by the Mac's number
  of the line each goes before: they stay when the lines are dropped, and the chat built anew puts
  them back after their turn's last records. A chat catches up on what came since its kept lines
  and shows it only once all of it has come: a session that ran all day while the phone was away
  is megabytes, minutes through the relay. So it asks for at most `catchUpLines` (`subscribe` with
  `from_line` and `tail`), and when `caught_up`'s `first_line` is past its kept lines, it starts
  over there, as a chat opened for the first time.
- New `.swift` files join the project by themselves (synchronized groups: the iPhone's `Aeon/`,
  the Mac's `AeonMac/`, `Common/` in both, the extension's `Notifications/`); no need to touch
  `project.pbxproj`. A file name is unique within a target: `Common/` and `Aeon/` can't both have
  one.
- The Mac app (`AeonMac` target) is a client like the phone, sandboxed, with the same bundle id
  from `Signing.xcconfig`; its entitlements are its own target's (`AeonMac.entitlements`), and its
  key is in the data protection keychain (`Keychain.swift`). A view the Mac needs moves from
  `Aeon/` to `Common/` with `git mv`; what differs by platform stays in `#if os(iOS)`. Both apps
  share one String Catalog, `Common/Localizable.xcstrings`. The Mac's chat is its own view: the
  ForeskoChatSDK is iOS only, and `AeonChat` gives the Mac only its types.
