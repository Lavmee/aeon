//! Wire protocol between a phone (or any client) and `aeond` on the Mac.
//!
//! Transport: one iroh QUIC connection with ALPN [`ALPN`]. Every request opens its
//! own bidirectional stream. Each stream carries newline-delimited JSON: the client
//! writes one [`Request`] first, then the daemon answers with [`Response`] frames.
//! A `Run` stream stays open in both directions: the client may keep sending
//! [`RunInput`] frames (permission decisions, follow-up messages, interrupt).
//! Closing the client's send side ends the stream. A run outlives its stream: a phone
//! that lost it (the app was in the background) takes the run over with `AttachRun`.
//! A run tells of the agent at work in the same terms for every agent (see [`run`]).
//!
//! A `Subscribe` stream of any session also says what Claude's requests carry
//! besides the conversation (`ContextBase`), as the transcript records it.
//!
//! `ListAgents` gives the agents the daemon serves sessions of, each with its permission modes
//! (see [`agent`]). `ListCommands` gives the slash commands an agent's session in a folder can
//! run, for the phone's composer: a message that starts with `/name` runs that command.
//! `ListModels` gives the models an agent on the Mac offers, as its own model picker lists them.
//!
//! `SetPush` gives the daemon where to send this phone's push notifications: a session
//! on the Mac that waits for a decision while nobody uses the Mac. An app the developer built
//! for themselves gives its device token, and the Mac signs pushes with the developer's key; an
//! app from the App Store gives a push relay's handle instead (`PushRelay`, see [`push`]).
//! `DecisionRoute` says, and changes, whether those decisions go to a phone or to the Mac's own
//! dialog.
//!
//! `Update` says where the daemon stands with updating itself from the project's releases, and
//! changes how it updates, checks or installs one: what `aeond update` does on the machine.
//!
//! A decision an agent waits on (a permission, its questions, a plan) says what it is and which
//! replies the agent takes (see [`decision`]), on the stream that follows the session or run and in
//! `Decisions`; a client answers any of them with `Reply`, whoever holds it.
//!
//! Transcript lines reach a phone without their pictures' bytes; `Image` gives one picture
//! when the phone shows it: of a line, by its place there, or a file a phone sent.
//!
//! Sessions open in Claude Code on the Mac (the desktop app, a terminal) are
//! reached through the `aeon` mod inside them instead of a second Claude:
//! a `Subscribe` stream also carries their state, how full their context is and
//! their permission requests, and `Request::Desktop` sends messages, stops turns and
//! compacts. `Pin` pins a session in the desktop app's sidebar, or
//! unpins it, through the mod of any session open in that app.
//!
//! An agent that keeps its sessions in a host process of its own (DeepSeek Harness) serves them to
//! the daemon through a plugin there, over a socket of the daemon's (see [`host`]): to a client
//! they are sessions open on the Mac like those above, of another agent.

use anyhow::{Context, Result};
use futures_util::StreamExt;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio_util::codec::{FramedRead, LinesCodec};

pub mod agent;
pub mod decision;
pub mod host;
pub mod push;
pub mod run;
pub mod timeline;

pub const ALPN: &[u8] = b"aeon/0";
/// What the app spoke when it was cc-remote (bundle id `tech.annexflow.ccremote`): the daemon takes
/// it too, so a phone with that app keeps working until the new one is installed and paired.
pub const OLD_ALPN: &[u8] = b"cc-remote/0";

/// Largest single frame. Transcript lines with screenshots can be several MB.
pub const MAX_FRAME_BYTES: usize = 64 * 1024 * 1024;
/// The largest file a phone may put on the Mac (`Request::Upload`).
pub const MAX_UPLOAD_BYTES: usize = 20 * 1024 * 1024;

/// URI scheme encoded in the pairing QR code:
/// `aeon://pair?id=<endpoint id>&token=<one-time token>&name=<host name>`
pub const PAIR_SCHEME: &str = "aeon://pair";

#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Request {
    /// Allowed for anyone. Tells the client whether it is already paired.
    Hello,
    /// Allowed for anyone. Exchanges a one-time token from the QR code for a
    /// permanent place on the daemon's device allowlist.
    Pair {
        token: String,
        device_name: String,
        /// What the app is: `mac` for the Mac app; a phone says nothing.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        kind: Option<String>,
    },
    /// Recent sessions, newest first; with `before_ms`, the page of those that changed before
    /// then. Answered with `Sessions`.
    ListSessions {
        limit: Option<usize>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        before_ms: Option<u64>,
    },
    /// The newest `limit` sessions as `Sessions`, then `SessionsChanged` with each session that
    /// changed (its transcript, whether it runs, whether it is open on the Mac) until the client
    /// closes the stream: a list that stays current without asking again.
    WatchSessions {
        limit: Option<usize>,
        /// Also every decision Claude waits on, in any session, as `Decisions` frames: the first
        /// right after `Sessions`, then what changes. Following them doesn't watch the sessions.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        decisions: Option<bool>,
    },
    /// The transcript lines before `before_line`, at most `limit` of them, as `Entry` frames
    /// (`Record` frames with `timeline`), then `HistoryEnd`: older pages of a session already
    /// followed with `Subscribe`.
    History {
        session_id: String,
        before_line: u64,
        limit: u64,
        /// The lines as the timeline has them (`Response::Record`) rather than as the agent wrote
        /// them. An older daemon sends `Entry` frames whatever it says.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        timeline: Option<bool>,
    },
    /// Streams transcript entries from `from_line` (0-based), then keeps
    /// streaming new entries as they are appended. Without `from_line`,
    /// `tail` starts that many lines before the end (default: from the start).
    /// With both, the backlog begins at `from_line` unless that is more than `tail` lines before
    /// the end: then there, and `CaughtUp::first_line` says so. A session of an agent with a host
    /// of its own, and a daemon from before, begin at `from_line` whatever `tail` says.
    Subscribe {
        session_id: String,
        from_line: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tail: Option<u64>,
        /// Whether the stream counts as watching the session, as it does without this: its
        /// decisions then wait for a client rather than show in Claude's window on the Mac, and no
        /// push is sent for it. A client changes it on the open stream with `SubscribeInput`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        watch: Option<bool>,
        /// The lines as the timeline has them (`Response::Record`), as `History` sends them.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        timeline: Option<bool>,
    },
    /// Runs Claude Code headless. With `session_id` it resumes that session in
    /// the session's own working directory; without it, it starts a new
    /// session in `cwd`.
    Run {
        session_id: Option<String>,
        cwd: Option<String>,
        prompt: String,
        permission_mode: Option<String>,
        model: Option<String>,
        /// Whether Claude thinks before it answers; the Mac's settings decide when absent.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thinking: Option<bool>,
        /// How hard Claude works: one of the model's `effort_levels` (`low` to `max`); the
        /// model's default when absent.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
        /// Fast mode, for a model that has it: faster output, at a higher price.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        fast: Option<bool>,
        /// The client takes the run over again with `AttachRun` if it loses the stream: until
        /// then Claude's permission requests wait for it. Without it, those of a lost client are
        /// denied at once, as a client from before `AttachRun` would never answer them.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        rejoins: Option<bool>,
        /// The run tells of the agent at work with `RunEvent` frames rather than Claude Code's
        /// own `stream-json` (`Claude`). An older daemon sends `Claude` frames whatever this
        /// says.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        events: Option<bool>,
    },
    /// Takes over the run this daemon has in the session, as the `Run` stream it began on:
    /// answered with `RunAttached`, the permission requests Claude still waits on, then the
    /// run's frames; or at once with `RunFinished` when nothing runs there. The stream the run
    /// had until then ends: one client follows a run at a time. An older daemon closes the
    /// stream without an answer.
    AttachRun {
        session_id: String,
        /// As `Run::events`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        events: Option<bool>,
    },
    /// Starts a session of an agent with a host of its own (one `ListAgents` gives besides
    /// Claude) in `cwd`, with a first message: answered with `Started` once the agent has it,
    /// then followed with `Subscribe` and driven with `Desktop`, as a session open on the Mac.
    /// Claude's sessions start with `Run`. An older daemon closes the stream.
    Start {
        agent: String,
        cwd: String,
        text: String,
        /// The client's id for the message, as `DesktopAction::Message` has it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        id: Option<String>,
        /// One of the agent's modes (`AgentInfo::modes`); the agent's own default when absent.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mode: Option<String>,
        /// One of `ListModels`' values for the agent, and its effort; the agent's defaults when
        /// absent.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
    },
    /// Acts on a session that is open in an interactive Claude Code on the Mac
    /// (the desktop app, a terminal) through the `aeon` mod running inside
    /// it. Answered with `Done` or `Error`.
    Desktop { session_id: String, action: DesktopAction },
    /// Pins or unpins a session the agent can change (`SessionInfo::in_sidebar`).
    /// A position moves an existing Codex pin. An ordinary pin is idempotent.
    Pin {
        session_id: String,
        pinned: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        position: Option<PinPosition>,
    },
    /// Sessions and messages with these words, the newest sessions first: `SearchHits` frames as
    /// they are found, then `SearchEnd`. Sessions match by their name, last prompt, folder or
    /// branch; messages by what the person or Claude wrote, not tools' input and output. Closing
    /// the client's side stops it. With `session_id`, only that session; with `before_ms`, the
    /// sessions that changed before then, as `SearchEnd` says to go on. An older daemon closes
    /// the stream.
    Search {
        query: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        limit: Option<usize>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        before_ms: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        session_id: Option<String>,
    },
    /// Gives the daemon's run in the session what its own stream would (`RunInput`), without
    /// taking it over: a decision from a notification or another window. Answered with `Done`, or
    /// `Error` when nothing runs there or the request no longer waits. The client that follows
    /// the run hears `PermissionResolved` for a decision. An older daemon closes the stream.
    RunInput { session_id: String, input: RunInput },
    /// Answers a decision the session waits on (`Response::PermissionRequest`, `Decision`), with
    /// one of the replies its `ask` offers, wherever it waits: the session open on the Mac, or
    /// the daemon's run, followed by this client or another. Answered with `Done`, or `Error` when
    /// it no longer waits or its agent doesn't take that reply. The stream that follows the
    /// session or run hears `PermissionResolved`. An older daemon closes the stream.
    Reply { session_id: String, request_id: String, reply: decision::Reply },
    /// Puts a file from the phone on the Mac, for a message to name: Claude
    /// reads it from there, images and PDFs included. Answered with `Uploaded`.
    /// A message names each file on a line of its own, `[Attached: <path>]`.
    Upload {
        /// The file's name on the phone; the daemon keeps a safe form of it.
        name: String,
        /// The bytes, base64; at most `MAX_UPLOAD_BYTES` of them.
        data: String,
    },
    /// The agents the daemon serves sessions of, with their permission modes. Answered with
    /// `Agents`.
    ListAgents,
    /// Lists the immediate subfolders of an absolute path, or of the daemon user's home.
    ListFolders {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        path: Option<String>,
    },
    /// The slash commands a session of `agent` (none: the first of `Agents`) in `cwd` can run
    /// from a phone, as the agent on the Mac last listed them for that folder (or for another,
    /// when it hasn't yet). Answered with `Commands`; an empty list when none was seen yet, or the
    /// daemon serves no such agent.
    ListCommands {
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent: Option<String>,
    },
    /// The models a run of `agent` (none: the first of `Agents`) can start with, as the agent on
    /// the Mac lists them for its own picker (Claude's desktop app's too). Answered with `Models`.
    ListModels {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent: Option<String>,
    },
    /// Where this phone takes push notifications, or none to stop them. Answered with `Done`.
    SetPush {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        target: Option<PushTarget>,
    },
    /// Sends this phone a push to show that they reach it. Answered with `Done`, or `Error` with
    /// why not: no key on the Mac, no token from this phone, APNs refused.
    TestPush,
    /// Where the decisions of the sessions open on the Mac go, after setting it to `set` for every
    /// phone. Answered with `DecisionRoute`.
    DecisionRoute {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        set: Option<DecisionRoute>,
    },
    /// Where the daemon stands with updating itself, after doing what is asked: `mode` sets how it
    /// updates, `check` asks GitHub for the newest release now, `install` checks and installs a
    /// newer release once the daemon runs nothing, whatever the mode. Answered with `Update`, or
    /// `Error` when GitHub couldn't be asked.
    Update {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mode: Option<UpdateMode>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        check: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        install: bool,
    },
    /// One picture with its bytes. Answered with `Image`, or `Error` when there is none there.
    Image { source: ImageSource },
    /// Takes back a message that waits for the session's turn to end (`DesktopAction::Message`,
    /// `RunInput::Message` with this `id`). Answered with `Done`, or `Error` once Claude has it.
    WithdrawMessage { session_id: String, id: String },
    /// Puts other words in a message that waits for the session's turn to end. Answered with
    /// `Done`, or `Error` once Claude has it.
    EditMessage { session_id: String, id: String, text: String },
    /// Sends a message that waits for the turn to end into the turn under way, as words typed on
    /// the Mac while Claude works: only in a session open on the Mac whose mod `steers`
    /// (`DesktopPresence::steers`). Answered with `Done`, or `Error` once Claude has it.
    SendMessageNow { session_id: String, id: String },
    /// What Claude Code keeps on this machine that a phone may carry to another one: projects'
    /// memory, skills, mods and settings. Answered with `ClaudeInventory`. The phone matches
    /// two machines' inventories and moves files between them with `ClaudeRead` and
    /// `ClaudeWrite`: machines don't talk to each other.
    ClaudeInventory,
    /// Files of the inventory with their bytes, by their paths in it. Answered with
    /// `ClaudeFiles`; only a project's memory and skills are read.
    ClaudeRead { paths: Vec<String> },
    /// Puts files of another machine's inventory here, with their modification times, sets
    /// settings and installs mods. Answered with `ClaudeWritten`.
    ClaudeWrite {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<ClaudeFile>,
        /// Top-level keys of Claude Code's `settings.json` to set to these values.
        #[serde(default, skip_serializing_if = "serde_json::Map::is_empty")]
        settings: serde_json::Map<String, Value>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        plugins: Vec<PluginInstall>,
    },
}

/// What Claude Code keeps on a machine, for `Request::ClaudeInventory`. Paths are relative to
/// Claude Code's folder (`~/.claude`).
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
pub struct ClaudeInventory {
    /// Projects with a git remote: Claude Code's own (those it has transcripts or memory for)
    /// and, on a server, clones it has none for yet, whose memory a phone may bring.
    #[serde(default)]
    pub projects: Vec<ClaudeProject>,
    /// The files of the skills in `skills/`, but those the account syncs itself (`synced`).
    #[serde(default)]
    pub skills: Vec<ClaudeEntry>,
    /// Mods, enabled or not, with where they come from.
    #[serde(default)]
    pub plugins: Vec<ClaudePlugin>,
    /// `settings.json`, but the mods' keys (`enabledPlugins`, `extraKnownMarketplaces`).
    #[serde(default)]
    pub settings: serde_json::Map<String, Value>,
}

/// A project, by the folder Claude Code keeps it under in `projects/`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ClaudeProject {
    /// The folder's name, the project's path with every other character than letters and
    /// digits as `-`: where its memory is, `projects/<key>/memory/`.
    pub key: String,
    /// The project's folder on the machine.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// Its git remote as `host/owner/repo` (`github.com/Lavmee/aeon`): how a project is
    /// told on two machines, whose paths differ.
    pub remote: String,
    /// The memory files, `projects/<key>/memory/<name>`.
    #[serde(default)]
    pub memory: Vec<ClaudeEntry>,
}

/// A file of the inventory and when it last changed.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ClaudeEntry {
    pub path: String,
    pub mtime_ms: u64,
}

/// A file of the inventory with its bytes, base64.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ClaudeFile {
    pub path: String,
    pub data: String,
    pub mtime_ms: u64,
}

/// A mod, `name@marketplace`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ClaudePlugin {
    pub id: String,
    pub enabled: bool,
    /// Where its marketplace comes from; none when the machine doesn't say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<PluginSource>,
}

/// A marketplace's source, as `claude plugin marketplace add` takes it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct PluginSource {
    /// `github` (`owner/repo`), `git` and `url` (a URL), `directory` (a folder on that machine).
    pub kind: String,
    pub value: String,
    /// A folder's git remote, `host/owner/repo`: the same marketplace on another machine is
    /// that machine's clone of it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<String>,
}

/// A mod to install: its marketplace added from `source`, then `id` installed from it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct PluginInstall {
    pub id: String,
    pub source: String,
}

/// How installing a mod went.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct PluginResult {
    pub id: String,
    pub ok: bool,
    #[serde(default)]
    pub note: String,
}

/// Where a picture a phone asks for is.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ImageSource {
    /// The `index`-th picture of line `line` of the session's transcript, numbered as
    /// `Subscribe` and `History` number lines. Pictures are counted from 0 in the message's
    /// blocks in order, a tool result's own blocks where the result is, and after them the
    /// picture files the line's call gave the person, which are read where the line says.
    Line { session_id: String, line: u64, index: u32 },
    /// A file a phone sent (`Uploaded`), while the Mac keeps it.
    Upload { path: String },
}

/// Where Claude's decisions in the sessions open on the Mac go: its permissions, its questions
/// and its plans to approve. The daemon keeps one for all phones. In every route but `Mac`, while
/// nobody uses the Mac and a phone takes pushes, they wait for a phone as long as the session
/// does.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum DecisionRoute {
    /// To a phone while it has the session open, and for half a minute after it leaves (its app
    /// went to the background, the connection dropped); otherwise to the Mac's own dialog.
    #[default]
    WhileOpen,
    /// To the phones first, with a push when none has the session open; to the Mac's dialog after
    /// three minutes without an answer.
    Phone,
    /// To the Mac's own dialog alone: a phone shows them, to be answered there.
    Mac,
}

/// How the daemon updates itself from the project's releases on GitHub (`Request::Update`), as
/// `aeond update --mode` sets it.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum UpdateMode {
    /// Checks every six hours and installs a newer release once it runs nothing.
    #[default]
    Auto,
    /// Checks every six hours; installs only when asked.
    Check,
    /// Doesn't ask GitHub by itself: checks and installs only when asked.
    Off,
}

/// Where the daemon stands with updating itself (`Response::Update`). Versions are
/// `major.minor.patch`, as `Hello` gives the daemon's.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
pub struct UpdateState {
    /// The daemon's own version.
    pub current: String,
    pub mode: UpdateMode,
    /// The newest release at the last check, when it is newer than the daemon.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest: Option<String>,
    /// When the daemon last asked GitHub, in ms since the epoch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checked_at_ms: Option<u64>,
    /// `latest` goes in as soon as the daemon runs nothing: no run for a device, no turn under way
    /// in a session open on the Mac, no decision or message waiting.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub queued: bool,
    /// The release being installed: the daemon restarts as it goes in, and connections drop.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub installing: Option<String>,
    /// A newer release that failed to install: `update.log` in the daemon's home says why.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failed: Option<String>,
    /// Why this daemon can't replace itself: it wasn't installed by the release's installer, or may
    /// not write where it was. It is then updated the way it was installed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cannot: Option<String>,
}

/// A phone's address at Apple's push service (APNs), as its app registered it: its own token,
/// for the Mac to push with the developer's key, or a push relay's handle (`relay`), and then
/// no token, team or topic.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct PushTarget {
    /// The device token, in hex.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub token: String,
    /// The app's bundle id, which pushes are sent to.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub topic: String,
    /// The Apple developer team the app is signed by: the key that signs pushes is that team's.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub team: String,
    /// A build from Xcode, served by APNs' development environment.
    #[serde(default)]
    pub sandbox: bool,
    /// Also a push when Claude finishes a turn nobody sees, besides the decisions waiting.
    /// An app that doesn't say takes decisions only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished: Option<bool>,
    /// Pushes go through this relay rather than straight to APNs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay: Option<PushRelay>,
    /// The phone's language (`ru`, `en-GB`: its first preferred one), for the words of the pushes
    /// the Mac writes itself. None, or one the Mac has no words in: English.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
}

/// A push relay (the API in [`push`]) for this phone and this Mac.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct PushRelay {
    /// The relay's address, `https://…`.
    pub url: String,
    /// What the relay made of the phone's token for this Mac (`push::Registered`).
    pub handle: String,
    /// 32 bytes in base64, the phone's for this Mac: what a push says is sealed with it, for the
    /// phone to open and the relay not.
    pub key: String,
}

/// What a phone can do to a session open on the Mac (`Request::Desktop`).
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DesktopAction {
    /// A message, submitted as if typed in that session. While Claude works there it waits on
    /// the daemon, to go once the turn ends: until then `WithdrawMessage` and `EditMessage` reach
    /// it by `id`, the phone's own.
    Message {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        id: Option<String>,
    },
    /// Stops the running turn.
    Interrupt,
    /// Compacts the conversation, as `/compact` there does: only between turns. How it went
    /// comes on the session's `Subscribe` stream as `Compacted`.
    Compact,
    /// Answers a `PermissionRequest` that came on a `Subscribe` stream.
    Decide {
        request_id: String,
        decision: DesktopDecision,
        /// Shown to Claude when denying.
        message: Option<String>,
        /// Replaces the tool input when allowing: the answers to Claude's questions
        /// (`AskUserQuestion` with `answers`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        updated_input: Option<Value>,
        /// Claude Code's `PermissionUpdate` list to apply when allowing: the mode a
        /// plan goes on in (`setMode` after `ExitPlanMode`), edits without asking from now on.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        updated_permissions: Option<Value>,
    },
    /// Puts the session in another permission mode at once, as its menu on the Mac would: only a
    /// lower one (`plan` < `default` < `acceptEdits` < `auto` < `bypassPermissions`), which the
    /// desktop app takes from the session itself; a higher one it puts to the person at the Mac.
    /// Only where `DesktopSettings::sets_mode`. A refusal comes on `Subscribe` as
    /// `DesktopRefused`.
    SetMode { mode: String },
    /// Puts a model and effort over the Mac's for the session's requests from the next one on,
    /// until it is taken off (both none) or Claude there starts again: the desktop app lets no
    /// session change its own, so its menu goes on showing its own, and the mod shows over the
    /// prompt there what the phone put. `title` is what it shows (`Sonnet 5.5 · низкое`).
    Override {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
    },
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DesktopDecision {
    Allow,
    Deny,
    /// Leave it to the person at the Mac: the session shows its own dialog.
    Ask,
}

/// Frames a client may send on an open `Run` stream after the request.
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RunInput {
    PermissionDecision {
        request_id: String,
        allow: bool,
        /// Shown to Claude when denying.
        message: Option<String>,
        /// Replaces the tool input when allowing (defaults to the original).
        updated_input: Option<Value>,
        /// Claude Code's `PermissionUpdate` list to apply when allowing: the mode a
        /// plan goes on in (`setMode` after `ExitPlanMode`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        updated_permissions: Option<Value>,
    },
    /// A follow-up user message in the same run. While a turn runs it waits on the daemon and
    /// goes once the turn ends, one per turn: until then `WithdrawMessage` and `EditMessage`
    /// reach it by `id`, the phone's own.
    Message {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        id: Option<String>,
    },
    /// Stops the current turn.
    Interrupt,
}

/// Frames a client may send on an open `Subscribe` stream after the request. A daemon from before
/// them reads and ignores them.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SubscribeInput {
    /// The stream watches the session from now on, or no longer does (`Request::Subscribe`'s
    /// `watch`): a window of a desktop client watches only while it is the one in front.
    Watch { on: bool },
}

#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Response {
    Hello {
        daemon_version: String,
        host_name: String,
        paired: bool,
    },
    Paired {
        host_name: String,
    },
    Sessions {
        sessions: Vec<SessionInfo>,
        /// Older sessions follow: ask for them with `before_ms`.
        #[serde(default)]
        more: bool,
    },
    /// Sessions that changed since the last frame of a `WatchSessions` stream, and those gone.
    SessionsChanged {
        sessions: Vec<SessionInfo>,
        #[serde(default)]
        removed: Vec<String>,
    },
    /// The account's subscription limits as Claude last saw them (`WatchSessions`): sent when the
    /// stream opens, if known, and again whenever a figure moves.
    Limits {
        windows: Vec<LimitWindow>,
        /// When they were read, in ms since the epoch: they come with Claude's requests, so they
        /// age while nothing runs.
        observed_at_ms: u64,
    },
    /// A `History` page was sent: its first line, `0` when it reached the start.
    HistoryEnd {
        from_line: u64,
    },
    /// One raw transcript line (`Subscribe`, `History`).
    Entry {
        line: u64,
        entry: Value,
    },
    /// The session's agent isn't running on the Mac, and the daemon is opening its app
    /// (`Subscribe`, a session of an agent with a host of its own): the backlog comes once it is
    /// up, which takes a few seconds. `agent` is its `AgentInfo::id`.
    AgentStarting {
        agent: String,
    },
    /// One transcript line as the timeline has it (`Subscribe`, `History` with `timeline`).
    Record(timeline::Record),
    /// The backlog has been sent; what follows is live (`Subscribe`).
    CaughtUp {
        next_line: u64,
        /// The first line the backlog had: older ones are there for `History`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        first_line: Option<u64>,
    },
    /// One raw `stream-json` message from the Claude Code CLI (`Run` without `events`). A
    /// `result` also carries `aeon_transcript_lines`, how many complete lines the session's
    /// transcript had as it came: the turn's end goes after them, which the transcript's stream
    /// may bring after the result.
    Claude {
        event: Value,
    },
    /// What the agent in a run is at (`Run` with `events`).
    RunEvent {
        event: run::RunEvent,
    },
    /// Claude wants to use a tool and is waiting for an answer: a
    /// `PermissionDecision` on a `Run` stream, or `DesktopAction::Decide` for
    /// one that came on a `Subscribe` stream (a session open on the Mac).
    PermissionRequest {
        request_id: String,
        tool_name: String,
        input: Value,
        tool_use_id: Option<String>,
        /// Human-readable summary from the CLI, when it gives one.
        description: Option<String>,
        /// The call, as the timeline tells of it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tool: Option<timeline::Tool>,
        /// What the decision is, and the replies its agent takes.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ask: Option<decision::Ask>,
        /// The call the asking call is made under: for a subagent's, the call that started the
        /// subagent (a `Tool` of kind `agent`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent_call: Option<String>,
    },
    RunFinished {
        session_id: Option<String>,
        exit_code: Option<i32>,
    },
    /// `AttachRun` reached the run: when it started, in ms since the epoch, and whether Claude is
    /// in a turn; between turns it waits for a message, or for its work in the background
    /// (told again after this: `RunEvent::Tasks`, or `system` events `task_started` without
    /// `task_notification`).
    RunAttached {
        started_at_ms: u64,
        in_turn: bool,
    },
    /// A message that waited for the turn to end (`RunInput::Message` with this `id`) went to
    /// Claude: a turn of its own follows the `result` this frame comes before. A client that
    /// closes its side after a `result` keeps it open then, to answer what Claude asks in that
    /// turn.
    MessageSent {
        id: String,
    },
    /// Whether the session is open in Claude Code on the Mac and working
    /// (`Subscribe`): sent once caught up, then on every change.
    DesktopState {
        open: bool,
        busy: bool,
        surface: Option<String>,
        /// Its mod compacts for a phone (`DesktopPresence::compacts`).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        compacts: bool,
        /// Its mode, model and effort (`DesktopPresence::settings`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        settings: Option<DesktopSettings>,
        /// Claude Code is compacting the conversation (`DesktopPresence::compacting_since`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        compacting_since: Option<u64>,
        /// Its mod takes `SendMessageNow` (`DesktopPresence::steers`).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        steers: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hook_control: Option<HookControl>,
        /// What it waits on at the Mac (`DesktopPresence::waiting_for`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        waiting_for: Option<String>,
        /// The clients' messages held for it that Claude doesn't have yet, oldest first: a client
        /// that opens the session shows them where it shows its own on their way. None for a
        /// session whose messages the daemon doesn't hold: one of an agent with a host of its own,
        /// which keeps its queue itself, or one not open on the Mac.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        messages: Option<Vec<HeldMessage>>,
    },
    /// The session's mod could not do a `DesktopAction::SetMode` or `Override` (`Subscribe`):
    /// why, in the desktop app's words.
    DesktopRefused {
        error: String,
    },
    /// How full the session's context window is, as Claude Code on the Mac measured it
    /// (`Subscribe`, a session the mod reported on): sent once caught up, when known, and again
    /// after each turn.
    Context {
        /// What Claude's last answer was given: none until the first answer after the session
        /// started or was compacted.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tokens: Option<u64>,
        /// The model's context window.
        window: u64,
        /// What fills it, as `/context` estimates it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parts: Option<ContextParts>,
        /// Where Claude Code compacts the conversation by itself, in tokens: it may be well short
        /// of the window (about 400K of a 1M one). None while it doesn't, and from a mod of before.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        compact_at: Option<u64>,
    },
    /// What each of Claude's requests carries besides the conversation, in tokens, as the
    /// transcript last recorded it (`Subscribe`, any session): sent once caught up, when known,
    /// and again when it changes. The conversation is the rest of what the last answer was given.
    ContextBase {
        /// The system prompt.
        system: u64,
        /// The tool definitions given up front; those loaded on demand count as conversation.
        tools: u64,
    },
    /// A `DesktopAction::Compact` ended (`Subscribe`): `error` says why nothing was compacted.
    Compacted {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    /// A `PermissionRequest` is no longer waiting: on a `Subscribe` stream, answered (here, by
    /// another client, or at the Mac) or abandoned; on a `Run` stream, answered by another client
    /// (`Request::RunInput`).
    PermissionResolved {
        request_id: String,
    },
    /// Decisions Claude waits on across the sessions (`WatchSessions` with `decisions`): those
    /// that began waiting since the last such frame, and those that no longer wait. The first
    /// frame has every one, and comes even when there are none.
    Decisions {
        waiting: Vec<Decision>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        settled: Vec<DecisionKey>,
    },
    /// What a `Request::Search` found in one session: the session, with its name or messages
    /// matching, and those messages.
    SearchHits {
        sessions: Vec<SessionInfo>,
        #[serde(default)]
        messages: Vec<MessageHit>,
    },
    /// A `Request::Search` ended: `more` when it stopped at its limit or its time with sessions
    /// left, which `before_ms` goes on to.
    SearchEnd {
        more: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        before_ms: Option<u64>,
    },
    /// The session `Request::Start` started.
    Started {
        session_id: String,
    },
    /// `Request::Desktop` was carried out.
    Done,
    /// Where `Request::Upload` put the file on the Mac.
    Uploaded {
        path: String,
    },
    /// The agents of `Request::ListAgents`; the first is the one a session or request without
    /// `agent` is of.
    Agents {
        agents: Vec<agent::AgentInfo>,
    },
    /// The absolute path opened by `Request::ListFolders` and the names of its subfolders.
    Folders {
        path: String,
        folders: Vec<String>,
    },
    /// The slash commands of `Request::ListCommands`, in the order the agent lists them.
    Commands {
        commands: Vec<SlashCommand>,
    },
    /// The models of `Request::ListModels`, in the agent's order: its default first.
    Models {
        models: Vec<ModelOption>,
    },
    /// Where the decisions of the sessions open on the Mac go now (`Request::DecisionRoute`).
    DecisionRoute {
        route: DecisionRoute,
    },
    /// Where the daemon stands with updating itself (`Request::Update`).
    Update {
        update: UpdateState,
    },
    /// The picture of `Request::Image`: its type (`image/png`) and its bytes, base64.
    Image {
        media_type: String,
        data: String,
    },
    ClaudeInventory {
        inventory: ClaudeInventory,
    },
    ClaudeFiles {
        files: Vec<ClaudeFile>,
    },
    ClaudeWritten {
        written: usize,
        #[serde(default)]
        plugins: Vec<PluginResult>,
    },
    Error {
        message: String,
    },
}

/// A decision Claude waits on (`Response::Decisions`): what a `PermissionRequest` says, and
/// where it waits.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Decision {
    pub session_id: String,
    pub request_id: String,
    pub tool_name: String,
    /// The tool's input, as Claude gave it.
    pub input: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_use_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// The call, as the timeline tells of it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool: Option<timeline::Tool>,
    /// What the decision is, and the replies its agent takes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ask: Option<decision::Ask>,
    /// The session's name, as a push titles it: a notification needs no list for it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// The session's agent (`AgentInfo::id`); none is the first, Claude Code. A client places the
    /// decision by it without the session in its list.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// Who answers it: the session open on the Mac (`DesktopAction::Decide`), or the daemon's
    /// run (`Request::RunInput`).
    pub held_by: Holder,
    /// When Claude asked, in ms since the epoch.
    pub asked_at_ms: u64,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Holder {
    Desktop,
    Run,
}

/// A message a `Request::Search` found, in a line of its session's transcript: `Subscribe` from a
/// little before `line` shows it in place.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct MessageHit {
    pub session_id: String,
    /// Numbered as `Subscribe` and `History` number lines.
    pub line: u64,
    /// Who wrote it: `user` or `assistant`.
    pub role: String,
    /// The words around the first match, on one line, with `…` where cut.
    pub snippet: String,
    /// Where the query is in `snippet`, as `[start, end)` in UTF-16 code units (`NSRange`).
    pub ranges: Vec<[u32; 2]>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<String>,
}

/// A decision by its place: request ids are only unique within their session.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq, Hash)]
pub struct DecisionKey {
    pub session_id: String,
    pub request_id: String,
}

/// One window of the subscription's limits.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct LimitWindow {
    /// `five_hour`, `seven_day`, or another the account has.
    pub kind: String,
    /// How much of it is used, 0 to 100.
    pub used_percent: f64,
    /// When it starts over, in ms since the epoch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at_ms: Option<u64>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct SessionInfo {
    pub id: String,
    /// The agent's id (`Response::Agents`); none for Claude Code, the first.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// Folder name under `~/.claude/projects`.
    pub project: String,
    pub cwd: Option<String>,
    pub title: Option<String>,
    pub last_prompt: Option<String>,
    pub git_branch: Option<String>,
    /// `claude-desktop`, `cli`, `sdk-…` — who created the session.
    pub entrypoint: Option<String>,
    pub updated_at_ms: u64,
    pub size_bytes: u64,
    /// True while this daemon is running Claude in this session.
    pub running: bool,
    /// Set while the session is open in Claude Code on the Mac (the desktop
    /// app, a terminal) with the `aeon` mod loaded.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub desktop: Option<DesktopPresence>,
    /// When the turn Claude is in started (a run of the daemon's, or a turn of the session open
    /// on the Mac), in ms since the epoch; none while idle.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub busy_since_ms: Option<u64>,
    /// The last turn ended in an error and nothing was said since: its kind, as Claude Code names
    /// it (`rate_limit`, `server_error`, `authentication_failed`, …).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    /// Its place among the pinned rows in the agent's sidebar, from zero.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned: Option<u32>,
    /// The session (its id) it is shown under in the Pinned section: it was started from that one,
    /// which is pinned. An app that doesn't know it shows the session as pinned, in its place.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned_under: Option<String>,
    /// The agent offers pinning and unpinning through `Request::Pin`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub in_sidebar: bool,
}

/// Where to move a pinned chat. An empty position moves it to the end.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct PinPosition {
    /// The ID of the pin to put the chat immediately before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub before: Option<String>,
}

/// A slash command a phone can run: a message `/name args`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct SlashCommand {
    /// Without the slash: `compact`, `code-review`, `engineering:debug`.
    pub name: String,
    /// The line Claude Code's menu shows for it.
    pub description: String,
    /// What it takes after the name, as the command says it: `[file]`, `<pr>`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argument_hint: Option<String>,
}

/// A model a run can start with, as its agent lists it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ModelOption {
    /// What the agent takes: for Claude Code, what `claude --model` takes: an alias (`opus`), a
    /// full id (`claude-opus-4-6`), or `default`.
    pub value: String,
    /// It stands for the account's default, which a run gets without `model`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_default: bool,
    /// The agent's picker keeps it under "More models", past the ones it shows first.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub more: bool,
    /// `Opus 5.5`; `Default (recommended)` for `default`.
    pub display_name: String,
    /// The name without its maker's, where there is little room (a chip): `V4-Pro` for
    /// `DeepSeek-V4-Pro`. None when it is the display name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub short_name: Option<String>,
    /// Claude Code's line on what it is good for.
    #[serde(default)]
    pub description: String,
    /// The model the value stands for now (`claude-opus-5-5`): which one the default is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved_model: Option<String>,
    /// The effort levels it takes, from `low` to `max`; none for a model without effort, whose
    /// thinking is only on or off.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub effort_levels: Vec<String>,
    /// The level a run gets without `effort`: the model's own, or the one set for it on the Mac.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
    /// Whether it has fast mode.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub fast_mode: bool,
}

/// What fills a context window, in tokens, as `/context` estimates it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ContextParts {
    /// The system prompt and memory files (CLAUDE.md).
    pub system: u64,
    /// Tool definitions: Claude Code's own, MCP servers', agents and skills listed.
    pub tools: u64,
    /// The conversation.
    pub messages: u64,
}

/// A client's message held for a session open on the Mac that Claude doesn't have yet
/// (`Response::DesktopState`): it waits for the turn under way to end, or, sent now, for the tool
/// calls running.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct HeldMessage {
    /// The client's id of it (`DesktopAction::Message`).
    pub id: String,
    pub text: String,
    /// Sent into the turn under way (`Request::SendMessageNow`): Claude takes it after the tool
    /// calls running, and it can no longer be changed or taken back.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub now: bool,
    /// When the daemon got it, in ms since the epoch.
    pub at: u64,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct DesktopPresence {
    /// Where it is drawn: `desktop`, `terminal`, …
    pub surface: Option<String>,
    /// A turn is running.
    pub busy: bool,
    /// Its mod compacts the conversation for a phone (`DesktopAction::Compact`): a mod of a
    /// session opened before the mod could stays as it was until Claude starts again.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub compacts: bool,
    /// Its mode, model and effort, as its mod last read them; none from a mod of before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settings: Option<DesktopSettings>,
    /// Claude Code is compacting the conversation there (`/compact`, its own threshold, a phone's
    /// `DesktopAction::Compact`) since this moment, in ms since the epoch: no turn's work shows
    /// meanwhile. None between compactions, and from a mod of before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compacting_since: Option<u64>,
    /// Its mod sends a waiting message into the running turn (`Request::SendMessageNow`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub steers: bool,
    /// Codex can take a note or a stop request at its next hook in this turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hook_control: Option<HookControl>,
    /// What it waits on at the Mac, in Claude Code's words: `permission prompt`, `input needed`,
    /// `dialog open`, `goal proposal`, `sandbox request`, `worker request`. None while it waits on
    /// nobody, and from a mod of before. A session of an agent with a host of its own waits on a
    /// decision held for clients too: its kind (`decision::AskKind`), `permission`, `questions` or
    /// `plan`, unless the host says what else it waits on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting_for: Option<String>,
}

/// Controls offered by the plugin in a thread owned by another Codex process.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum HookControl {
    Ready,
    Stopping,
}

/// What a session open on the Mac runs with, as its mod read it: the desktop app's own menus
/// (`get_session` of its `ccd_session_mgmt`), and what a phone put over them.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq, Default)]
pub struct DesktopSettings {
    /// The permission mode: `default`, `acceptEdits`, `plan`, `auto`, `bypassPermissions`.
    /// None in a terminal, which doesn't tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    /// The model the Mac runs it on (`claude-opus-5-5`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Its effort level there; none in a terminal, or for a model without effort.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    /// The model a phone put over the Mac's (`DesktopAction::Override`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub override_model: Option<String>,
    /// The effort a phone put over the Mac's.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub override_effort: Option<String>,
    /// Its mode can be lowered from a phone (`DesktopAction::SetMode`): a session of the desktop
    /// app; a terminal's can't.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub sets_mode: bool,
}

/// Reads newline-delimited JSON frames.
pub struct FrameReader<R> {
    inner: FramedRead<R, LinesCodec>,
}

impl<R: AsyncRead + Unpin> FrameReader<R> {
    pub fn new(reader: R) -> Self {
        Self { inner: FramedRead::new(reader, LinesCodec::new_with_max_length(MAX_FRAME_BYTES)) }
    }

    /// `Ok(None)` when the peer closed its side cleanly.
    pub async fn next<T: DeserializeOwned>(&mut self) -> Result<Option<T>> {
        let Some(line) = self.next_raw().await? else { return Ok(None) };
        serde_json::from_str(&line).with_context(|| format!("bad frame: {}", truncate(&line, 200))).map(Some)
    }

    /// The next non-empty frame as raw JSON text.
    pub async fn next_raw(&mut self) -> Result<Option<String>> {
        loop {
            match self.inner.next().await {
                None => return Ok(None),
                Some(line) => {
                    let line = line.context("reading frame")?;
                    if !line.trim().is_empty() {
                        return Ok(Some(line));
                    }
                }
            }
        }
    }
}

/// Writes an `Entry` frame around a transcript line that is JSON already, without parsing it
/// into a tree and writing it out again.
pub async fn write_frame<W: AsyncWrite + Unpin, T: Serialize>(w: &mut W, msg: &T) -> Result<()> {
    let mut buf = serde_json::to_vec(msg)?;
    buf.push(b'\n');
    w.write_all(&buf).await.context("writing frame")?;
    Ok(())
}

pub fn truncate(s: &str, max_chars: usize) -> String {
    let mut out: String = s.chars().take(max_chars).collect();
    if s.chars().count() > max_chars {
        out.push('…');
    }
    out
}

/// Pairing URI shown as a QR code by `aeond pair`. `os` is the daemon's
/// (`std::env::consts::OS`): the phone speaks of a Mac or of a server by it.
pub fn pair_uri(endpoint_id: &str, token: &str, host_name: &str, os: &str) -> String {
    format!("{PAIR_SCHEME}?id={endpoint_id}&token={token}&name={}&os={}", percent_encode(host_name), percent_encode(os))
}

#[derive(Debug, Clone, PartialEq)]
pub struct PairInfo {
    pub endpoint_id: String,
    pub token: String,
    pub host_name: Option<String>,
    /// None from a daemon older than the field: those ran on a Mac only.
    pub os: Option<String>,
}

pub fn parse_pair_uri(uri: &str) -> Result<PairInfo> {
    let query = uri
        .strip_prefix(PAIR_SCHEME)
        .and_then(|rest| rest.strip_prefix('?'))
        .with_context(|| format!("not a {PAIR_SCHEME} URI"))?;
    let (mut id, mut token, mut name, mut os) = (None, None, None, None);
    for pair in query.split('&') {
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        match k {
            "id" => id = Some(v.to_string()),
            "token" => token = Some(v.to_string()),
            "name" => name = Some(percent_decode(v)),
            "os" => os = Some(percent_decode(v)),
            _ => {}
        }
    }
    Ok(PairInfo { endpoint_id: id.context("missing id")?, token: token.context("missing token")?, host_name: name, os })
}

fn percent_encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(b) = u8::from_str_radix(std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or(""), 16)
        {
            out.push(b);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pair_uri_roundtrip() {
        let uri = pair_uri("abc123", "tok", "Sam's MacBook Pro", "linux");
        let info = parse_pair_uri(&uri).unwrap();
        assert_eq!(info.endpoint_id, "abc123");
        assert_eq!(info.token, "tok");
        assert_eq!(info.host_name.as_deref(), Some("Sam's MacBook Pro"));
        assert_eq!(info.os.as_deref(), Some("linux"));
        // From a daemon older than the field.
        let old = parse_pair_uri("aeon://pair?id=abc123&token=tok&name=Mac").unwrap();
        assert_eq!(old.os, None);
    }

    #[test]
    fn request_json_shape() {
        let subscribe = |watch| Request::Subscribe {
            session_id: "s".into(),
            from_line: Some(3),
            tail: None,
            watch,
            timeline: None,
        };
        // A phone's, as before the flag: it watches.
        assert_eq!(
            serde_json::to_string(&subscribe(None)).unwrap(),
            r#"{"type":"subscribe","session_id":"s","from_line":3}"#
        );
        assert_eq!(
            serde_json::to_string(&subscribe(Some(false))).unwrap(),
            r#"{"type":"subscribe","session_id":"s","from_line":3,"watch":false}"#
        );
        let input: SubscribeInput = serde_json::from_str(r#"{"type":"watch","on":true}"#).unwrap();
        assert_eq!(input, SubscribeInput::Watch { on: true });
        // The apps decode it by these names: a change here is a change in AeonCore too.
        assert_eq!(
            serde_json::to_string(&Response::AgentStarting { agent: "dsh".into() }).unwrap(),
            r#"{"type":"agent_starting","agent":"dsh"}"#
        );
    }

    #[test]
    fn decisions_are_asked_for_and_told_in_their_own_frames() {
        // A phone's watch, as before decisions: unchanged on the wire.
        let phone = Request::WatchSessions { limit: Some(50), decisions: None };
        assert_eq!(serde_json::to_string(&phone).unwrap(), r#"{"type":"watch_sessions","limit":50}"#);
        let frame: Response = serde_json::from_str(
            r#"{"type":"decisions","waiting":[{"session_id":"s","request_id":"r","tool_name":"Bash","input":{},"held_by":"run","asked_at_ms":5}]}"#,
        )
        .unwrap();
        let Response::Decisions { waiting, settled } = frame else { panic!("not decisions") };
        assert_eq!((waiting[0].held_by, waiting[0].asked_at_ms), (Holder::Run, 5));
        assert!(settled.is_empty(), "absent when nothing settled");
        let input = RunInput::PermissionDecision {
            request_id: "r".into(),
            allow: true,
            message: None,
            updated_input: None,
            updated_permissions: None,
        };
        let json = serde_json::to_value(Request::RunInput { session_id: "s".into(), input }).unwrap();
        assert_eq!(json["type"], "run_input");
        assert_eq!(json["input"]["type"], "permission_decision");
    }

    #[test]
    fn search_hits_say_where_the_words_are() {
        let ask = Request::Search { query: "ci".into(), limit: None, before_ms: None, session_id: None };
        assert_eq!(serde_json::to_string(&ask).unwrap(), r#"{"type":"search","query":"ci"}"#);
        let end: Response = serde_json::from_str(r#"{"type":"search_end","more":false}"#).unwrap();
        assert!(matches!(end, Response::SearchEnd { more: false, before_ms: None }));
        let hit = MessageHit {
            session_id: "s".into(),
            line: 3,
            role: "user".into(),
            snippet: "fix CI".into(),
            ranges: vec![[4, 6]],
            timestamp: None,
        };
        assert_eq!(
            serde_json::to_value(&hit).unwrap(),
            serde_json::json!({"session_id": "s", "line": 3, "role": "user", "snippet": "fix CI", "ranges": [[4, 6]]})
        );
    }

    #[test]
    fn run_says_thinking_only_when_chosen() {
        let run = |thinking, effort: Option<&str>, fast| Request::Run {
            session_id: Some("s".into()),
            cwd: None,
            prompt: "p".into(),
            permission_mode: None,
            model: None,
            thinking,
            effort: effort.map(str::to_string),
            fast,
            rejoins: None,
            events: None,
        };
        let plain = serde_json::to_string(&run(None, None, None)).unwrap();
        assert!(!plain.contains("thinking") && !plain.contains("effort") && !plain.contains("fast"));
        assert!(serde_json::to_string(&run(Some(false), None, None)).unwrap().contains(r#""thinking":false"#));
        let tuned = serde_json::to_string(&run(None, Some("xhigh"), Some(true))).unwrap();
        assert!(tuned.contains(r#""effort":"xhigh""#) && tuned.contains(r#""fast":true"#));
        let old: Request = serde_json::from_str(
            r#"{"type":"run","session_id":"s","cwd":null,"prompt":"p","permission_mode":null,"model":null}"#,
        )
        .unwrap();
        assert!(matches!(
            old,
            Request::Run { thinking: None, effort: None, fast: None, rejoins: None, events: None, .. }
        ));
    }

    #[test]
    fn attach_run_json_shape() {
        let json = serde_json::to_string(&Request::AttachRun { session_id: "s".into(), events: None }).unwrap();
        assert_eq!(json, r#"{"type":"attach_run","session_id":"s"}"#);
        let events: Request = serde_json::from_str(r#"{"type":"attach_run","session_id":"s","events":true}"#).unwrap();
        assert!(matches!(events, Request::AttachRun { events: Some(true), .. }));
        let attached: Response =
            serde_json::from_str(r#"{"type":"run_attached","started_at_ms":5,"in_turn":false}"#).unwrap();
        assert!(matches!(attached, Response::RunAttached { started_at_ms: 5, in_turn: false }));
        let sent = serde_json::to_string(&Response::MessageSent { id: "m2".into() }).unwrap();
        assert_eq!(sent, r#"{"type":"message_sent","id":"m2"}"#);
        let tasks = Response::RunEvent {
            event: run::RunEvent::Tasks { tasks: vec![run::RunTask { id: "b1".into(), title: None }] },
        };
        assert_eq!(
            serde_json::to_string(&tasks).unwrap(),
            r#"{"type":"run_event","event":{"type":"tasks","tasks":[{"id":"b1"}]}}"#
        );
    }

    #[test]
    fn desktop_json_shape() {
        let json = serde_json::to_string(&Request::Desktop {
            session_id: "s".into(),
            action: DesktopAction::Decide {
                request_id: "r".into(),
                decision: DesktopDecision::Ask,
                message: None,
                updated_input: None,
                updated_permissions: None,
            },
        })
        .unwrap();
        assert_eq!(
            json,
            r#"{"type":"desktop","session_id":"s","action":{"type":"decide","request_id":"r","decision":"ask","message":null}}"#
        );
        let info: SessionInfo = serde_json::from_str(
            r#"{"id":"s","project":"p","cwd":null,"title":null,"last_prompt":null,"git_branch":null,"entrypoint":null,"updated_at_ms":0,"size_bytes":0,"running":false}"#,
        )
        .unwrap();
        assert_eq!(info.desktop, None, "older daemons send no desktop field");
    }

    #[test]
    fn pin_json_shape() {
        let json =
            serde_json::to_string(&Request::Pin { session_id: "s".into(), pinned: false, position: None }).unwrap();
        assert_eq!(json, r#"{"type":"pin","session_id":"s","pinned":false}"#);
        for (position, before) in [(r#"{"before":"next"}"#, Some("next")), ("{}", None)] {
            let frame = format!(r#"{{"type":"pin","session_id":"s","pinned":true,"position":{position}}}"#);
            let request = serde_json::from_str::<Request>(&frame).unwrap();
            assert!(matches!(&request, Request::Pin { position: Some(p), .. } if p.before.as_deref()==before));
            assert_eq!(serde_json::to_string(&request).unwrap(), frame);
        }
        let bare = r#"{"id":"s","project":"p","cwd":null,"title":null,"last_prompt":null,"git_branch":null,"entrypoint":null,"updated_at_ms":0,"size_bytes":0,"running":false}"#;
        let mut info: SessionInfo = serde_json::from_str(bare).unwrap();
        assert!(!info.in_sidebar, "an older daemon's sessions offer no pinning");
        assert_eq!(serde_json::to_string(&info).unwrap(), bare, "a session out of the sidebar says nothing of it");
        info.in_sidebar = true;
        assert!(serde_json::to_string(&info).unwrap().ends_with(r#","in_sidebar":true}"#));
    }

    #[test]
    fn decide_carries_answers_and_mode() {
        let older: DesktopAction =
            serde_json::from_str(r#"{"type":"decide","request_id":"r","decision":"allow","message":null}"#).unwrap();
        assert!(matches!(older, DesktopAction::Decide { updated_input: None, updated_permissions: None, .. }));
        let newer: RunInput = serde_json::from_str(
            r#"{"type":"permission_decision","request_id":"r","allow":true,"updated_input":{"answers":{"Q":"A"}},"updated_permissions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}]}"#,
        )
        .unwrap();
        let RunInput::PermissionDecision { updated_input, updated_permissions, .. } = newer else {
            panic!("not a decision")
        };
        assert_eq!(updated_input.unwrap()["answers"]["Q"], "A");
        assert_eq!(updated_permissions.unwrap()[0]["mode"], "acceptEdits");
    }

    #[test]
    fn context_says_only_what_is_known() {
        let compact = serde_json::to_string(&DesktopAction::Compact).unwrap();
        assert_eq!(compact, r#"{"type":"compact"}"#);
        let fresh =
            serde_json::to_string(&Response::Context { tokens: None, window: 200_000, parts: None, compact_at: None })
                .unwrap();
        assert_eq!(fresh, r#"{"type":"context","window":200000}"#);
        let full: Response = serde_json::from_str(
            r#"{"type":"context","tokens":124000,"window":1000000,"parts":{"system":3000,"tools":15000,"messages":106000},"compact_at":400000}"#,
        )
        .unwrap();
        let Response::Context { tokens, parts, compact_at, .. } = full else { panic!("not a context") };
        assert_eq!(tokens, Some(124_000));
        assert_eq!(parts.unwrap().tools, 15_000);
        assert_eq!(compact_at, Some(400_000));
        let compacted = serde_json::to_string(&Response::Compacted { error: None }).unwrap();
        assert_eq!(compacted, r#"{"type":"compacted"}"#);
        let base = serde_json::to_string(&Response::ContextBase { system: 12_000, tools: 43_000 }).unwrap();
        assert_eq!(base, r#"{"type":"context_base","system":12000,"tools":43000}"#);
    }

    #[test]
    fn mode_and_model_go_and_come_as_the_phone_spells_them() {
        let mode = serde_json::to_string(&DesktopAction::SetMode { mode: "plan".into() }).unwrap();
        assert_eq!(mode, r#"{"type":"set_mode","mode":"plan"}"#);
        let over = DesktopAction::Override {
            model: Some("sonnet".into()),
            effort: Some("low".into()),
            title: Some("Sonnet".into()),
        };
        assert_eq!(
            serde_json::to_string(&over).unwrap(),
            r#"{"type":"override","model":"sonnet","effort":"low","title":"Sonnet"}"#
        );
        let off: DesktopAction = serde_json::from_str(r#"{"type":"override"}"#).unwrap();
        assert!(matches!(off, DesktopAction::Override { model: None, effort: None, title: None }));

        let settings = DesktopSettings {
            mode: Some("auto".into()),
            model: Some("claude-opus-5-5".into()),
            effort: Some("xhigh".into()),
            override_model: Some("sonnet".into()),
            override_effort: None,
            sets_mode: true,
        };
        let state = Response::DesktopState {
            open: true,
            busy: false,
            surface: Some("desktop".into()),
            compacts: true,
            settings: Some(settings),
            compacting_since: Some(1_764_700_000_000),
            steers: true,
            hook_control: None,
            waiting_for: Some("permission prompt".into()),
            messages: Some(vec![
                HeldMessage { id: "m1".into(), text: "and the tests".into(), now: false, at: 1_764_700_001_000 },
                HeldMessage { id: "m2".into(), text: "stop".into(), now: true, at: 1_764_700_002_000 },
            ]),
        };
        assert_eq!(
            serde_json::to_string(&state).unwrap(),
            r#"{"type":"desktop_state","open":true,"busy":false,"surface":"desktop","compacts":true,"settings":{"mode":"auto","model":"claude-opus-5-5","effort":"xhigh","override_model":"sonnet","sets_mode":true},"compacting_since":1764700000000,"steers":true,"waiting_for":"permission prompt","messages":[{"id":"m1","text":"and the tests","at":1764700001000},{"id":"m2","text":"stop","now":true,"at":1764700002000}]}"#
        );
        // What an old daemon sends reads as a session that takes messages between turns alone,
        // waits on nobody, and says nothing of the messages it holds.
        let old: Response =
            serde_json::from_str(r#"{"type":"desktop_state","open":true,"busy":true,"surface":"desktop"}"#).unwrap();
        assert!(matches!(old, Response::DesktopState { steers: false, waiting_for: None, messages: None, .. }));
        let now: Request = serde_json::from_str(r#"{"type":"send_message_now","session_id":"s","id":"m"}"#).unwrap();
        assert!(matches!(now, Request::SendMessageNow { session_id, id } if session_id == "s" && id == "m"));
        let refused = serde_json::to_string(&Response::DesktopRefused { error: "no".into() }).unwrap();
        assert_eq!(refused, r#"{"type":"desktop_refused","error":"no"}"#);
    }

    #[test]
    fn commands_json_shape() {
        let req: Request = serde_json::from_str(r#"{"type":"list_commands","cwd":"/Users/me/app"}"#).unwrap();
        assert!(matches!(req, Request::ListCommands { cwd, agent: None } if cwd == "/Users/me/app"));
        let of: Request = serde_json::from_str(r#"{"type":"list_commands","cwd":"/a","agent":"dsh"}"#).unwrap();
        assert!(matches!(of, Request::ListCommands { agent: Some(agent), .. } if agent == "dsh"));
        let reply = Response::Commands {
            commands: vec![
                SlashCommand { name: "compact".into(), description: "Clear history".into(), argument_hint: None },
                SlashCommand {
                    name: "review".into(),
                    description: "Review a PR".into(),
                    argument_hint: Some("<pr>".into()),
                },
            ],
        };
        assert_eq!(
            serde_json::to_value(&reply).unwrap(),
            serde_json::json!({"type": "commands", "commands": [
                {"name": "compact", "description": "Clear history"},
                {"name": "review", "description": "Review a PR", "argument_hint": "<pr>"},
            ]})
        );
    }

    #[test]
    fn decision_route_json_shape() {
        // The phone says the routes by these names: a change here is a change in AeonCore too.
        let read: Request = serde_json::from_str(r#"{"type":"decision_route"}"#).unwrap();
        assert!(matches!(read, Request::DecisionRoute { set: None }));
        let set: Request = serde_json::from_str(r#"{"type":"decision_route","set":"phone"}"#).unwrap();
        assert!(matches!(set, Request::DecisionRoute { set: Some(DecisionRoute::Phone) }));
        for (route, name) in
            [(DecisionRoute::WhileOpen, "while_open"), (DecisionRoute::Phone, "phone"), (DecisionRoute::Mac, "mac")]
        {
            assert_eq!(
                serde_json::to_value(Response::DecisionRoute { route }).unwrap(),
                serde_json::json!({"type": "decision_route", "route": name})
            );
        }
    }

    #[test]
    fn update_json_shape() {
        // The apps read and set updates by these names: a change here is a change in AeonCore too.
        let read: Request = serde_json::from_str(r#"{"type":"update"}"#).unwrap();
        assert!(matches!(read, Request::Update { mode: None, check: false, install: false }));
        assert_eq!(
            serde_json::to_string(&Request::Update { mode: Some(UpdateMode::Off), check: false, install: true })
                .unwrap(),
            r#"{"type":"update","mode":"off","install":true}"#
        );
        let up_to_date = Response::Update { update: UpdateState { current: "0.8.0".into(), ..Default::default() } };
        assert_eq!(
            serde_json::to_value(up_to_date).unwrap(),
            serde_json::json!({"type": "update", "update": {"current": "0.8.0", "mode": "auto"}}),
            "what isn't so is left out"
        );
        let waiting = UpdateState {
            current: "0.8.0".into(),
            mode: UpdateMode::Check,
            latest: Some("0.9.0".into()),
            checked_at_ms: Some(1_700_000_000_000),
            queued: true,
            installing: None,
            failed: Some("0.9.0".into()),
            cannot: None,
        };
        assert_eq!(
            serde_json::to_value(Response::Update { update: waiting }).unwrap(),
            serde_json::json!({"type": "update", "update": {
                "current": "0.8.0", "mode": "check", "latest": "0.9.0", "checked_at_ms": 1_700_000_000_000u64,
                "queued": true, "failed": "0.9.0",
            }})
        );
    }

    #[test]
    fn models_json_shape() {
        let req: Request = serde_json::from_str(r#"{"type":"list_models"}"#).unwrap();
        assert!(matches!(req, Request::ListModels { agent: None }), "a client from before agents asks for Claude's");
        assert_eq!(
            serde_json::to_string(&Request::ListModels { agent: Some("dsh".into()) }).unwrap(),
            r#"{"type":"list_models","agent":"dsh"}"#
        );
        let reply = Response::Models {
            models: vec![
                ModelOption {
                    value: "default".into(),
                    is_default: true,
                    more: false,
                    display_name: "Default (recommended)".into(),
                    description: "Opus 5.5 · Best for everyday tasks".into(),
                    resolved_model: Some("claude-opus-5-5".into()),
                    effort_levels: vec!["low".into(), "medium".into(), "high".into(), "xhigh".into(), "max".into()],
                    default_effort: Some("medium".into()),
                    fast_mode: true,
                    short_name: None,
                },
                ModelOption {
                    value: "claude-haiku-4-5".into(),
                    is_default: false,
                    more: true,
                    display_name: "Haiku 4.5".into(),
                    description: String::new(),
                    resolved_model: None,
                    effort_levels: Vec::new(),
                    default_effort: None,
                    fast_mode: false,
                    short_name: None,
                },
            ],
        };
        assert_eq!(
            serde_json::to_value(&reply).unwrap(),
            serde_json::json!({"type": "models", "models": [
                {"value": "default", "is_default": true, "display_name": "Default (recommended)", "description": "Opus 5.5 · Best for everyday tasks",
                 "resolved_model": "claude-opus-5-5", "effort_levels": ["low", "medium", "high", "xhigh", "max"],
                 "default_effort": "medium", "fast_mode": true},
                {"value": "claude-haiku-4-5", "more": true, "display_name": "Haiku 4.5", "description": ""},
            ]})
        );
        // As the daemon before effort sent it.
        let old: ModelOption = serde_json::from_str(r#"{"value":"opus","display_name":"Opus"}"#).unwrap();
        assert!(old.effort_levels.is_empty() && old.default_effort.is_none() && !old.fast_mode);
        assert_eq!(old.short_name, None, "a chip names it by its display name");
        let short: ModelOption =
            serde_json::from_str(r#"{"value":"ds/v4-pro","display_name":"DeepSeek-V4-Pro","short_name":"V4-Pro"}"#)
                .unwrap();
        assert_eq!(short.short_name.as_deref(), Some("V4-Pro"));
    }

    #[test]
    fn push_json_shape() {
        let set = Request::SetPush {
            target: Some(PushTarget {
                token: "ab12".into(),
                topic: "tech.app".into(),
                team: "TEAM".into(),
                sandbox: true,
                finished: Some(true),
                relay: None,
                language: None,
            }),
        };
        assert_eq!(
            serde_json::to_value(&set).unwrap(),
            serde_json::json!({"type": "set_push", "target": {"token": "ab12", "topic": "tech.app", "team": "TEAM", "sandbox": true, "finished": true}})
        );
        // An app from before finished turns' pushes.
        let old: Request =
            serde_json::from_str(r#"{"type":"set_push","target":{"token":"ab12","topic":"tech.app","team":"TEAM"}}"#)
                .unwrap();
        assert!(matches!(old, Request::SetPush { target: Some(PushTarget { finished: None, sandbox: false, .. }) }));
        let off: Request = serde_json::from_str(r#"{"type":"set_push"}"#).unwrap();
        assert!(matches!(off, Request::SetPush { target: None }));
        // Through a relay: no token, team or topic.
        let relayed: Request = serde_json::from_str(
            r#"{"type":"set_push","target":{"finished":true,"relay":{"url":"https://push.example","handle":"hd","key":"k"}}}"#,
        )
        .unwrap();
        let Request::SetPush { target: Some(target) } = relayed else { panic!("not set_push") };
        assert!(target.token.is_empty() && target.team.is_empty() && target.topic.is_empty());
        assert_eq!(
            target.relay,
            Some(PushRelay { url: "https://push.example".into(), handle: "hd".into(), key: "k".into() })
        );
        assert_eq!(
            serde_json::to_value(&target).unwrap(),
            serde_json::json!({"sandbox": false, "finished": true, "relay": {"url": "https://push.example", "handle": "hd", "key": "k"}})
        );
    }

    #[test]
    fn image_json_shape() {
        let line = Request::Image { source: ImageSource::Line { session_id: "s".into(), line: 42, index: 1 } };
        assert_eq!(
            serde_json::to_value(&line).unwrap(),
            serde_json::json!({"type": "image", "source": {"kind": "line", "session_id": "s", "line": 42, "index": 1}})
        );
        let upload: Request =
            serde_json::from_str(r#"{"type":"image","source":{"kind":"upload","path":"/u/a.jpg"}}"#).unwrap();
        assert!(matches!(upload, Request::Image { source: ImageSource::Upload { path } } if path == "/u/a.jpg"));
        let reply = Response::Image { media_type: "image/png".into(), data: "AAEC".into() };
        assert_eq!(
            serde_json::to_string(&reply).unwrap(),
            r#"{"type":"image","media_type":"image/png","data":"AAEC"}"#
        );
    }

    #[test]
    fn upload_json_shape() {
        let json = serde_json::to_string(&Request::Upload { name: "a.png".into(), data: "AAEC".into() }).unwrap();
        assert_eq!(json, r#"{"type":"upload","name":"a.png","data":"AAEC"}"#);
        let reply: Response = serde_json::from_str(r#"{"type":"uploaded","path":"/tmp/a.png"}"#).unwrap();
        assert!(matches!(reply, Response::Uploaded { path } if path == "/tmp/a.png"));
    }

    #[tokio::test]
    async fn frames_roundtrip() {
        let mut buf = Vec::new();
        write_frame(&mut buf, &Request::Hello).await.unwrap();
        write_frame(&mut buf, &RunInput::Interrupt).await.unwrap();
        let mut r = FrameReader::new(&buf[..]);
        assert!(matches!(r.next::<Request>().await.unwrap(), Some(Request::Hello)));
        assert!(matches!(r.next::<RunInput>().await.unwrap(), Some(RunInput::Interrupt)));
        assert!(r.next::<Request>().await.unwrap().is_none());
    }
}
