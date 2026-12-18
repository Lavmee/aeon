//! The agent host protocol: how an agent that keeps its sessions in a process of its own (DeepSeek
//! Harness's host) serves them to the daemon, through a plugin of Aeon's running in that process.
//!
//! The plugin is the agent's adapter: it turns the agent's events into the timeline
//! ([`Record`]), its decisions into [`Ask`]s, its models and modes into the catalogs, and puts the
//! daemon's requests in the agent's own terms. The daemon reads no format of the agent's.
//!
//! The plugin connects to [`SOCKET`] in the daemon's home (0600, in a 0700 folder) and keeps the
//! connection: newline-delimited JSON both ways, framed as the phone's protocol is. It speaks
//! first, with [`HostFrame::Hello`], then its sessions ([`HostFrame::Sessions`] with `full`) and
//! what its sessions wait on ([`HostFrame::Decision`]); the daemon answers with
//! [`DaemonFrame::Welcome`]. After that either side writes when it has something:
//!
//! - the host, what changes: sessions, their state, their decisions, how full their context is,
//!   the models and commands it offers;
//! - the daemon, requests ([`DaemonFrame::Request`], each answered by one [`HostFrame::Reply`]
//!   with its `id`), replies to decisions ([`DaemonFrame::Decide`]) and the end of a follow
//!   ([`DaemonFrame::Unfollow`]).
//!
//! A follow ([`HostRequest::Follow`]) sends the session's records from a line, then its reply
//! once the backlog is sent, then each new record as the agent writes it, until the daemon ends
//! it or the host can't go on ([`HostFrame::FollowEnded`]).
//!
//! The connection lost, the daemon takes what the host's sessions waited on as abandoned and the
//! sessions as closed; the plugin connects again and says everything anew. A frame of a type a
//! side doesn't know is read as `Unknown` and let be, and every field added later is optional.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::agent::AgentInfo;
use crate::decision::{Ask, Reply};
use crate::timeline::{Record, Tool};
use crate::{ContextParts, DesktopSettings, MessageHit, ModelOption, SlashCommand};

/// The socket in the daemon's home that hosts connect to.
pub const SOCKET: &str = "agents.sock";

/// The version of this protocol a side speaks: a host says it in `Hello`, the daemon in
/// `Welcome`. Each side reads the other's newer frames as far as it knows them.
pub const VERSION: u32 = 1;

/// What a host writes to the daemon.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostFrame {
    /// The first frame: whose sessions the host has, and how the daemon starts it again.
    Hello {
        /// The agent, with its permission modes as its own menu lists them.
        agent: AgentInfo,
        /// The agent's own version: `0.2.2-rc.5`.
        version: String,
        /// The plugin's version.
        plugin: String,
        /// The protocol's version the plugin speaks ([`VERSION`]).
        protocol: u32,
        /// How the daemon starts the host when it isn't running, for a client that asks for one
        /// of its sessions: none when it can't.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        launch: Option<Launch>,
    },
    /// The host's sessions: all of them with `full` (the daemon forgets the others), otherwise
    /// those that changed; and those gone.
    Sessions {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        sessions: Vec<HostSession>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        removed: Vec<String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        full: bool,
    },
    /// A session's state changed.
    State { session: String, state: SessionState },
    /// Records a follow sends, in the order of their lines: the backlog, then each new one.
    Records { follow: u64, records: Vec<Record> },
    /// A follow the host can't go on with: the session went away, or its record can't be read.
    FollowEnded {
        follow: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    /// A decision a session waits on. A host may say it again (after `Hello`): the daemon keeps
    /// one per `id`.
    Decision(HostDecision),
    /// A decision no longer waits, without the daemon's reply: it was answered at the agent's own
    /// window, withdrawn, or its turn ended.
    Settled { session: String, id: String },
    /// How full a session's context window is, as the agent measured it.
    Context {
        session: String,
        /// What its last request was given; none before the first since it started or compacted.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tokens: Option<u64>,
        window: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parts: Option<ContextParts>,
        /// Where the agent compacts the conversation by itself, in tokens.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        compact_at: Option<u64>,
    },
    /// The models a session can take, in the agent's order: its default first.
    Models { models: Vec<ModelOption> },
    /// The slash commands a session in `cwd` can run.
    Commands { cwd: String, commands: Vec<SlashCommand> },
    /// The answer to a [`DaemonFrame::Request`] of the same `id`: `error` in the person's words,
    /// or what the request asks for (none when it asks for nothing).
    Reply {
        id: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        value: Option<Value>,
    },
    /// A frame of a later protocol.
    #[serde(other)]
    Unknown,
}

/// What the daemon writes to a host.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DaemonFrame {
    /// The answer to `Hello`: the daemon serves the host's sessions.
    Welcome {
        /// The daemon's version.
        daemon: String,
        /// The protocol's version the daemon speaks ([`VERSION`]).
        protocol: u32,
    },
    /// Something for the host to do, answered by one `Reply` of the same `id`.
    Request { id: u64, request: HostRequest },
    /// A person's reply to a decision: one of its `ask`'s offers, or `Pass` to leave it to the
    /// agent's own window.
    Decide { session: String, id: String, reply: Reply },
    /// Stops a follow: the client that followed went.
    Unfollow { follow: u64 },
    /// A frame of a later protocol.
    #[serde(other)]
    Unknown,
}

/// What the daemon asks of a host.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostRequest {
    /// Sends the session's records from `from_line` (or a window of the latest the agent picks,
    /// about `tail` lines, or from the start) as `Records` frames of this `follow`, replies with
    /// [`Followed`] once they are sent, then sends each new record until `Unfollow`.
    Follow {
        follow: u64,
        session: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        from_line: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tail: Option<u64>,
    },
    /// The records before `before_line`, about `limit` lines of them: replied with [`Page`].
    History { session: String, before_line: u64, limit: u64 },
    /// A person's message: a turn of its own, after the one under way, or into the turn under way
    /// with `now`. While it waits, `Queue` reaches it by `message`, the client's own id.
    Prompt {
        session: String,
        message: String,
        text: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        now: bool,
    },
    /// Changes a message that waits for its turn.
    Queue { session: String, message: String, action: QueueAction },
    /// Change a sidebar pin through an agent that advertises this capability.
    Pin {
        session: String,
        pinned: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        position: Option<crate::PinPosition>,
    },
    /// Stops the turn under way.
    Cancel { session: String },
    /// Compacts the conversation; replied once it is done, `error` saying why nothing was.
    Compact { session: String },
    /// Puts the session in one of the agent's permission modes (`AgentInfo::modes`).
    SetMode { session: String, mode: String },
    /// Puts the session on a model (`ModelOption::value`) and effort from its next request; none
    /// keeps what it has.
    SetModel {
        session: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
    },
    /// Starts a session in `cwd` with a first message: replied with [`Created`].
    Create {
        cwd: String,
        message: String,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mode: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
    },
    /// A picture of a record, by its number among the record's pictures: replied with [`Image`].
    Image { session: String, line: u64, index: u32 },
    /// Messages with these words, in any session or only in `session`: replied with [`Found`].
    Search {
        query: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        session: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        limit: Option<usize>,
    },
    /// A request of a later protocol.
    #[serde(other)]
    Unknown,
}

/// What to do to a message that waits for its turn.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum QueueAction {
    /// Other words for it.
    Edit { text: String },
    /// Takes it back.
    Remove,
    /// Sends it into the turn under way.
    Steer,
}

/// How the daemon starts a host that isn't running.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Launch {
    /// Opens a Mac app by its bundle id, hidden and in the background: its host comes with it.
    MacApp { bundle_id: String },
    #[serde(other)]
    Unknown,
}

/// A session of a host's, as the daemon's list has it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
pub struct HostSession {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// What the person last asked, when the host knows it without reading the session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_prompt: Option<String>,
    /// When it last changed, in ms since the epoch.
    pub updated_at_ms: u64,
    /// Its place among the pinned sessions of the agent's own sidebar, from 0.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned: Option<u32>,
    /// The session can be pinned or unpinned through this host.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_pin: bool,
    /// Its last turn ended in an error and nothing was said since: its kind, in the agent's terms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    #[serde(default, skip_serializing_if = "SessionState::is_idle")]
    pub state: SessionState,
}

/// What a session of a host's is doing.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq, Default)]
pub struct SessionState {
    /// Another process runs this thread. Clients can queue messages for it, edit them
    /// and withdraw them. Its own server keeps control of the settings.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_queue: Option<Vec<crate::HeldMessage>>,
    /// Codex can take a note or a stop request at its next hook in this turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hook_control: Option<crate::HookControl>,
    /// A turn is under way.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub busy: bool,
    /// When the turn under way started, in ms since the epoch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub busy_since_ms: Option<u64>,
    /// The agent is compacting the conversation, since then, in ms since the epoch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compacting_since_ms: Option<u64>,
    /// What the session waits on at the agent's own window that a client can't answer, in the
    /// agent's words; none while it waits on nobody there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting_for: Option<String>,
    /// Its mode, model and effort, when the host knows them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settings: Option<DesktopSettings>,
}

impl SessionState {
    pub fn is_idle(&self) -> bool {
        *self == Self::default()
    }
}

/// A decision a session of a host's waits on.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct HostDecision {
    pub session: String,
    /// Unique within the host while it waits: the daemon keeps a host's decisions by it.
    pub id: String,
    /// The call it is about, as the timeline names calls.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub call: Option<String>,
    /// For a call made under another (a subagent's), that call.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_call: Option<String>,
    /// The agent's name of the tool, and the call's arguments as the agent has them, for a client
    /// that doesn't read `tool`.
    pub tool_name: String,
    #[serde(default)]
    pub input: Value,
    /// The call, as the timeline tells of it.
    pub tool: Tool,
    /// What the decision is, and the replies the agent takes.
    pub ask: Ask,
    /// Why the agent asks, in its words: what a call wants beyond what it may do.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// The agent's own window shows it too and takes its own answer: the first answer counts.
    /// Otherwise it waits for the daemon's reply alone, and `Pass` hands it to the window.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub beside: bool,
}

/// The reply to `Follow`: the lines the backlog spanned.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Followed {
    /// The backlog's first line: older ones are there for `History`.
    pub first_line: u64,
    /// The line the next record will have.
    pub next_line: u64,
}

/// The reply to `History`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Page {
    pub records: Vec<Record>,
    /// The page's first line: `0` when it reached the start.
    pub from_line: u64,
}

/// The reply to `Create`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Created {
    pub session: String,
}

/// The reply to `Image`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Image {
    /// `image/png`.
    pub media_type: String,
    /// Its bytes, base64.
    pub data: String,
}

/// The reply to `Search`: the messages found, newest sessions first, and the sessions whose
/// messages have the words where the agent can't say which line has them.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Found {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub messages: Vec<MessageHit>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sessions: Vec<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_frame_of_a_later_protocol_is_let_be() {
        let frame: HostFrame = serde_json::from_value(json!({"type": "telepathy", "session": "s"})).unwrap();
        assert_eq!(frame, HostFrame::Unknown);
        let frame: DaemonFrame =
            serde_json::from_value(json!({"type": "request", "id": 1, "request": {"type": "dance"}})).unwrap();
        assert_eq!(frame, DaemonFrame::Request { id: 1, request: HostRequest::Unknown });
    }

    #[test]
    fn an_idle_session_says_nothing_of_its_state() {
        let session = HostSession { id: "s".into(), updated_at_ms: 5, ..HostSession::default() };
        assert_eq!(serde_json::to_value(&session).unwrap(), json!({"id": "s", "updated_at_ms": 5}));
        let back: HostSession = serde_json::from_value(json!({"id": "s", "updated_at_ms": 5})).unwrap();
        assert_eq!(back, session);
    }

    #[test]
    fn a_decision_reads_flat() {
        let frame: HostFrame = serde_json::from_value(json!({
            "type": "decision",
            "session": "s",
            "id": "d1",
            "tool_name": "bash",
            "input": {"command": "ls"},
            "tool": {"name": "bash", "kind": "command", "command": "ls"},
            "ask": {"kind": "permission", "offers": [{"type": "allow"}, {"type": "deny"}]},
            "beside": true,
        }))
        .unwrap();
        let HostFrame::Decision(decision) = frame else { panic!("not a decision") };
        assert!(decision.beside);
        assert_eq!(decision.ask.offers.len(), 2);
    }
}
