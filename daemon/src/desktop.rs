//! The desktop bridge: sessions open in an interactive Claude Code on this Mac
//! (the desktop app, a terminal) reach the daemon through the `aeon` mod
//! running inside each of them, and phones reach those sessions through it.
//!
//! The mod speaks plain HTTP/1.1 over `bridge.sock` in the daemon's home
//! (0600, in a 0700 folder, and only from this user's processes):
//!
//! | `POST`           | body                                   | answer                         |
//! |------------------|----------------------------------------|--------------------------------|
//! | `/v1/poll`       | `{session, cwd, surface, busy, watched?, wait_ms?, compacts?, pins?, steers?, waiting_for?, instance?, active_at?}` | `{commands, watched}` |
//! | `/v1/event`      | `{session, kind: turn_start/turn_complete/end/compact_start/compact_end/compacted/refused/pinned/settled/state, id?, error?, waiting_for?, instance?}` | `{}` |
//! | `/v1/permission` | `{session, tool_name, input, tool_use_id, wait_ms?, beside?, hold_ms?}` or `{session, resume, hold_ms?}` | `{decision, message, updated_input?, updated_permissions?}`, or `{pending}` |
//! | `/v1/limits`     | `{windows: [{kind, used_percent, resets_at_ms}]}` | `{}`                 |
//! | `/v1/context`    | `{session, tokens?, window, parts?: {system, tools, messages}, compact_at?, instance?}` | `{}` |
//! | `/v1/commands`   | `{session, cwd, commands: [{name, description, builtin}]}` | `{}`        |
//! | `/v1/settings`   | `{session, mode?, model?, effort?, override_model?, override_effort?, sets_mode?, instance?}` | `{known}` |
//!
//! A poll is held up to `wait_ms` (at most 30 s) until there is something for
//! the mod: a command, or `watched` turning other than the mod last heard. A
//! session counts as open while a poll of its mod is held or came within a few
//! seconds.
//!
//! One session may be open in several processes at once, each with its own mod: the desktop app's
//! over SSH and a terminal's on the same server, or a terminal left open with it. Each mod says
//! which process it is (`instance`, drawn when it loads) and when the session was last opened or
//! had a turn there (`active_at`, ms since the epoch). The process with the latest leads: phones'
//! commands go to it alone, and the session's state, settings and context are its own. The others'
//! polls only keep them counted, and one that starts a turn leads from then on. Mods that don't
//! say count as one process, `""`, which never leads over one that does.
//!
//! Where a permission goes is the route a phone picked (`DecisionRoute`). By default it
//! is held for a phone while one is watching that session (has it open), or left it less than
//! half a minute ago, for at most three minutes; with `phone`, also while none watches, if a phone
//! takes push notifications (`push.rs`); with `mac`, never. While nobody uses the Mac and a phone
//! takes pushes, it is held for as long as the mod waits or until the Mac is used again, unless
//! the route is `mac`. Otherwise, and once no phone can answer it, the answer is `ask`, and the
//! session shows its own dialog.
//!
//! A permission is held as long as the mod's request waits for it. Claude Code ends a mod's request
//! after half a minute, so a mod that says `hold_ms` waits a request at a time: past that, the
//! answer is `{pending}` with the request's id, the permission stays held, and the mod asks again
//! with `resume` at once. One that doesn't ask again within `RESUME_WAIT` stopped waiting.
//!
//! Claude's questions the mod puts `beside` the session's own dialog, already up: they are held
//! for any phone that opens the session, whatever the route, for as long as the mod waits, and
//! call nobody with a push. Whichever answers first, the dialog or a phone, is the answer; once
//! the dialog was answered, the mod says `settled` with the call's `tool_use_id` as `id`, and the
//! phones' card goes.
//!
//! A session's context, as its mod last measured it, is kept while the daemon runs, after the
//! session closes too: the window it tells is what a phone can't read from the transcript.
//!
//! The desktop app's sidebar a phone changes through a mod too: `pin` goes to the mod of the
//! session pinned, when it is open in the app, or else of any other open there, and the mod says
//! how it went with a `pinned` event of the same `id`.
//!
//! A message from a phone waits for the turn to end, unless the phone sends it now
//! (`Request::SendMessageNow`): then it goes to a mod that `steers` with `now`, and enters the
//! running turn. While the session waits on the person at the Mac (a permission there, a question,
//! a dialog), the mod says what in its polls and with a `state` event (`waiting_for`).

use std::collections::{HashMap, VecDeque};
use std::convert::Infallible;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use aeon_proto::decision::{Ask, AskKind, Reply};
use aeon_proto::timeline::Tool;
use aeon_proto::{ContextParts, DecisionRoute, DesktopDecision, DesktopPresence, DesktopSettings, HeldMessage};
use anyhow::{Context, Result, bail};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::body::Incoming;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::net::UnixListener;
use tokio::sync::{Notify, broadcast, oneshot};

use crate::commands::Commands;
use crate::limits::Limits;
use crate::store::now_ms;

/// A session counts as open while its mod's poll is held, or came within this long.
const PRESENCE_TTL: Duration = Duration::from_secs(5);
/// The longest a poll is held.
const MAX_WAIT: Duration = Duration::from_secs(30);
/// The longest a permission waits for a phone before the Mac shows its own dialog.
pub(crate) const PERMISSION_WAIT: Duration = Duration::from_secs(180);
/// While nobody uses the Mac, the longest it waits for a phone, if the mod waits that long.
pub(crate) const AWAY_WAIT: Duration = Duration::from_secs(60 * 60);
/// How long a session's decisions still go to phones after the last one left it without saying
/// so: an app that went to the background for a moment, or a connection that dropped, comes back
/// to what it was asked rather than finding it gone to the Mac.
const LINGER: Duration = Duration::from_secs(30);
/// Largest request body the mod may send (a permission's tool input).
const MAX_BODY: usize = 8 * 1024 * 1024;
/// How long a phone's pin waits for a mod to say how it went: the app answers in a moment.
const PIN_WAIT: Duration = Duration::from_secs(15);
/// How soon a mod that was told a permission is still `pending` asks again; one that doesn't has
/// stopped waiting for it (Stop, the session closed, the mod reloaded).
const RESUME_WAIT: Duration = Duration::from_secs(10);

pub struct Desktop {
    state: Mutex<State>,
    /// Shared, not copied for each listener: a permission's input can be megabytes.
    events: broadcast::Sender<Arc<DesktopEvent>>,
    /// Wakes held polls: a command was queued, or a phone came or left.
    wake: Notify,
}

#[derive(Default)]
struct State {
    sessions: HashMap<String, Presence>,
    queues: HashMap<String, VecDeque<Command>>,
    pending: HashMap<String, Pending>,
    /// Permissions whose mod was told `pending` and is about to ask again, by request id.
    parked: HashMap<String, Parked>,
    /// Phones with the session open, by session.
    watchers: HashMap<String, usize>,
    /// When the last phone with the session open lost it, for those that may come back.
    left: HashMap<String, Instant>,
    /// Where decisions go, as a phone picked.
    route: DecisionRoute,
    /// A phone takes push notifications: one with the session closed hears of a decision.
    pushes: bool,
    /// How full each session's context was when its mod last measured it.
    contexts: HashMap<String, ContextUsage>,
    /// Nobody uses the Mac and a phone takes pushes: every session's decisions go to phones.
    away: bool,
    /// Pins a phone asked for, by their command's id, until a mod says how each went: why not,
    /// or nothing when done.
    pins: HashMap<String, oneshot::Sender<Option<String>>>,
    next_id: u64,
}

impl State {
    /// Decisions of the session go to a phone: by the route, and whether one has it open, takes
    /// pushes, or the Mac is left alone.
    fn reachable(&self, session: &str) -> bool {
        match self.route {
            DecisionRoute::WhileOpen => self.away || self.open(session),
            DecisionRoute::Phone => self.away || self.pushes || self.open(session),
            DecisionRoute::Mac => false,
        }
    }

    /// A phone has the session open, or had it a moment ago and may be back.
    fn open(&self, session: &str) -> bool {
        self.watchers.get(session).copied().unwrap_or(0) > 0
            || self.left.get(session).is_some_and(|at| at.elapsed() < LINGER)
    }

    /// The sessions whose held decisions no phone can answer any more.
    fn unreachable(&self) -> Vec<String> {
        let mut sessions: Vec<String> =
            self.pending.values().map(|p| p.session.clone()).filter(|s| !self.reachable(s)).collect();
        sessions.sort();
        sessions.dedup();
        sessions
    }

    fn is_busy(&self, session: &str) -> bool {
        self.sessions.get(session).is_some_and(|p| p.busy)
    }

    /// The session is open in this process, which leads among those it is open in.
    fn leads(&self, session: &str, instance: &str) -> bool {
        self.sessions.get(session).is_some_and(|p| p.leads(instance))
    }

    /// What the process says of the session counts: it leads, or the session is one this daemon
    /// doesn't know yet.
    fn heeds(&self, session: &str, instance: &str) -> bool {
        self.sessions.get(session).is_none_or(|p| p.hosted || p.leads(instance))
    }

    /// The session as clients see it. One of an agent's host waits on the decisions held here for
    /// it too, which its host doesn't count: on the oldest one's kind, unless the host said what
    /// else it waits on.
    fn public(&self, session: &str) -> Option<DesktopPresence> {
        let presence = self.sessions.get(session)?;
        let mut public = presence.public();
        if presence.hosted && public.waiting_for.is_none() {
            public.waiting_for = self
                .pending
                .values()
                .filter(|p| p.session == session)
                .min_by_key(|p| p.ask.asked_at_ms)
                .map(|p| waits_on(p.ask.ask.kind).to_string());
        }
        Some(public)
    }

    /// Something the mod may have now: anything but a message that waits for the turn while
    /// Claude works. A message the mod submits runs only once the turn ends anyway (a mod's prompt
    /// waits for an idle session); waiting here instead, it can still be taken back or changed from
    /// the phone.
    fn has_deliverable(&self, session: &str) -> bool {
        let busy = self.is_busy(session);
        self.queues.get(session).is_some_and(|q| q.iter().any(|c| !busy || !c.waits_for_turn()))
    }

    /// What the mod gets now: everything but messages that wait for the turn while Claude works,
    /// and of those the first alone, a turn of its own; the next waits for that turn to end.
    /// Messages sent now go into the running turn, and take no turn of their own.
    fn take_deliverable(&mut self, session: &str) -> Vec<Command> {
        let busy = self.is_busy(session);
        let Some(queue) = self.queues.get_mut(session) else { return Vec::new() };
        let mut out = Vec::new();
        let mut message_given = busy;
        queue.retain(|command| {
            let is_message = command.waits_for_turn();
            if is_message && message_given {
                return true;
            }
            message_given |= is_message;
            out.push(command.clone());
            false
        });
        if queue.is_empty() {
            self.queues.remove(session);
        }
        if busy && let Some(presence) = self.sessions.get_mut(session) {
            presence.given.extend(out.iter().filter(|c| !c.waits_for_turn()).filter_map(Command::held));
        }
        // The message just given starts a turn: the next waits as if it had started, until the
        // mod says how it stands.
        if !busy
            && out.iter().any(|c| matches!(c, Command::Message { .. }))
            && let Some(presence) = self.sessions.get_mut(session)
        {
            presence.set_busy(true);
        }
        out
    }
}

/// What a session waits on while a decision of this kind is held for it, in the words of the
/// protocol's `AskKind`.
fn waits_on(kind: AskKind) -> &'static str {
    match kind {
        AskKind::Permission => "permission",
        AskKind::Questions => "questions",
        AskKind::Plan => "plan",
        AskKind::Unknown => "decision",
    }
}

/// A session open here: in the processes whose mods poll for it, or in an agent's host. What its
/// mod tells is the leading process's.
#[derive(Default)]
struct Presence {
    /// The processes it is open in, by the id each one's mod drew; none in an agent's host.
    instances: HashMap<String, Instance>,
    surface: Option<String>,
    busy: bool,
    /// When its current turn started, in ms since the epoch.
    busy_since: Option<u64>,
    /// Driven by an agent's host, which says when it closes: it has no polls to lapse.
    hosted: bool,
    /// Its mod compacts for a phone: it says so in its polls, or it measured the context (a mod
    /// that does came with compacting).
    compacts: bool,
    /// Its mode, model and effort, as its mod last told them.
    settings: Option<DesktopSettings>,
    /// Its mod pins sessions in the desktop app's sidebar: a mod of before takes `pin` for a stop.
    pins: bool,
    /// When the compaction under way began, in ms since the epoch.
    compacting_since: Option<u64>,
    /// Its mod puts a message sent now into the running turn: a mod of before would hold it for
    /// the turn's end.
    steers: bool,
    hook_control: Option<aeon_proto::HookControl>,
    /// What the session waits on at the Mac, in Claude Code's words (`permission prompt`, `input
    /// needed`, `dialog open`, …); none while it doesn't, and from a mod of before.
    waiting_for: Option<String>,
    /// Phones' messages its mod took into the turn under way: Claude reads them after the tool
    /// calls running, and has them all by the turn's end, so they are clients' to show till then.
    given: Vec<HeldMessage>,
    host_queue: Option<Vec<HeldMessage>>,
}

/// One process a session is open in, as its mod's polls show it.
struct Instance {
    /// Polls of its mod held right now.
    held: u32,
    seen: Instant,
    /// When the session was last opened or had a turn there, in ms since the epoch.
    active_at: u64,
}

impl Instance {
    fn new() -> Self {
        Self { held: 0, seen: Instant::now(), active_at: 0 }
    }

    /// Its mod polls, or did a moment ago.
    fn alive(&self) -> bool {
        self.held > 0 || self.seen.elapsed() <= PRESENCE_TTL
    }
}

/// Something for the mod to do in its session, handed over on its next poll.
#[derive(Serialize, Clone, Debug)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Command {
    Message {
        id: String,
        text: String,
        /// Into the running turn, rather than a turn of its own once this one ends.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        now: bool,
        /// When it came, in ms since the epoch: for clients, not the mod.
        #[serde(skip)]
        at: u64,
    },
    Interrupt {
        id: String,
    },
    Compact {
        id: String,
    },
    Mode {
        id: String,
        mode: String,
    },
    Override {
        id: String,
        model: Option<String>,
        effort: Option<String>,
        title: Option<String>,
    },
    /// Pins a session in the desktop app's sidebar, or unpins it: `target` is the app's id of the
    /// session, or `self` for the mod's own.
    Pin {
        id: String,
        target: String,
        pinned: bool,
    },
}

impl Command {
    /// A message that goes once the turn under way ends, a turn of its own.
    fn waits_for_turn(&self) -> bool {
        matches!(self, Self::Message { now: false, .. })
    }

    /// A phone's message, as clients see it while it is held.
    fn held(&self) -> Option<HeldMessage> {
        match self {
            Self::Message { id, text, now, at } => {
                Some(HeldMessage { id: id.clone(), text: text.clone(), now: *now, at: *at })
            }
            _ => None,
        }
    }
}

struct Pending {
    session: String,
    ask: PermissionAsk,
    /// Held beside the session's own dialog: it stays for a phone that comes, and only the end of
    /// the turn, or the dialog's answer, takes it back.
    beside: bool,
    reply: Responder,
}

/// Who waits for a decision's answer, and in whose terms.
enum Responder {
    /// The mod of a session open in Claude Code: Claude Code's answer.
    Mod(oneshot::Sender<Answer>),
    /// The plugin of an agent's host: the person's reply, `Pass` to leave it to the agent's window.
    Host(oneshot::Sender<Reply>),
}

impl Responder {
    /// Leaves the decision to the agent's own window, which no phone can answer now.
    fn pass(self) {
        let _ = match self {
            Self::Mod(reply) => reply.send(Answer::ask()).map_err(drop),
            Self::Host(reply) => reply.send(Reply::Pass).map_err(drop),
        };
    }

    /// The decision is over without a reply (its turn ended, it was answered at the window): a
    /// mod that still asks hears it is the Mac's, a host already knows.
    fn drop_out(self) {
        if let Self::Mod(reply) = self {
            let _ = reply.send(Answer::ask());
        }
    }
}

/// A held permission between two requests of its mod: the answer it waits on, how long it may
/// still wait, and until when the mod's next request is due.
struct Parked {
    session: String,
    answer: oneshot::Receiver<Answer>,
    deadline: tokio::time::Instant,
    due: Instant,
}

#[derive(Clone, Debug)]
pub struct PermissionAsk {
    pub request_id: String,
    pub tool_name: String,
    pub input: Value,
    pub tool_use_id: Option<String>,
    /// What it is about in a few words, when Claude Code gives them (a run's request does).
    pub description: Option<String>,
    /// For a subagent's call, the call that started the subagent, when known (a run knows it).
    pub parent_call: Option<String>,
    /// When Claude asked, in ms since the epoch.
    pub asked_at_ms: u64,
    /// The call, as the timeline tells of it.
    pub tool: Tool,
    /// What the decision is, and the replies its agent takes.
    pub ask: Ask,
}

#[derive(Debug)]
struct Answer {
    decision: DesktopDecision,
    message: Option<String>,
    /// The phone's answers to Claude's questions, as the tool's new input.
    updated_input: Option<Value>,
    /// The mode a plan goes on in, as Claude Code's `PermissionUpdate` list.
    updated_permissions: Option<Value>,
}

impl Answer {
    /// Leaves the question to the person at the Mac.
    fn ask() -> Self {
        Self { decision: DesktopDecision::Ask, message: None, updated_input: None, updated_permissions: None }
    }
}

/// How full a session's context window is, as its mod measured it.
#[derive(Deserialize, Clone, Debug, PartialEq)]
pub struct ContextUsage {
    /// What Claude's last answer was given; none before the first answer after a start or a compaction.
    #[serde(default)]
    pub tokens: Option<u64>,
    pub window: u64,
    #[serde(default)]
    pub parts: Option<ContextParts>,
    /// Where Claude Code compacts the conversation by itself; none while it doesn't.
    #[serde(default)]
    pub compact_at: Option<u64>,
}

#[derive(Clone, Debug)]
pub enum DesktopEvent {
    State {
        session: String,
        presence: Option<DesktopPresence>,
    },
    Permission {
        session: String,
        ask: PermissionAsk,
        /// A phone that doesn't have the session open is called for it with a push. One held
        /// beside Claude's own dialog is the Mac's person's to answer, and calls nobody.
        calls: bool,
    },
    Resolved {
        session: String,
        request_id: String,
    },
    Context {
        session: String,
        context: ContextUsage,
    },
    /// A compaction a phone asked for ended; `error` says why nothing was compacted.
    Compacted {
        session: String,
        error: Option<String>,
    },
    /// The mod could not change the mode or the model as a phone asked.
    Refused {
        session: String,
        error: String,
    },
}

impl DesktopEvent {
    pub fn session(&self) -> &str {
        match self {
            Self::State { session, .. }
            | Self::Permission { session, .. }
            | Self::Resolved { session, .. }
            | Self::Context { session, .. }
            | Self::Compacted { session, .. }
            | Self::Refused { session, .. } => session,
        }
    }
}

impl Default for Desktop {
    fn default() -> Self {
        Self { state: Mutex::default(), events: broadcast::channel(256).0, wake: Notify::new() }
    }
}

impl Desktop {
    /// The bridge, with decisions going where a phone last picked.
    pub fn new(route: DecisionRoute) -> Self {
        let desktop = Self::default();
        desktop.state.lock().unwrap().route = route;
        desktop
    }

    pub fn events(&self) -> broadcast::Receiver<Arc<DesktopEvent>> {
        self.events.subscribe()
    }

    pub(crate) fn emit(&self, event: DesktopEvent) {
        // Nobody listening is fine.
        let _ = self.events.send(Arc::new(event));
    }

    pub fn presence(&self, session: &str) -> Option<DesktopPresence> {
        self.state.lock().unwrap().public(session)
    }

    /// The phones' messages held for the session that Claude doesn't have yet, in the order they
    /// came: those that wait for the turn or for the mod, and those its mod took into the turn
    /// under way. A host can also report messages waiting in another process.
    pub fn messages(&self, session: &str) -> Option<Vec<HeldMessage>> {
        let state = self.state.lock().unwrap();
        let presence = state.sessions.get(session)?;
        if presence.hosted {
            return presence.host_queue.clone();
        }
        let mut messages = presence.given.clone();
        messages.extend(state.queues.get(session).into_iter().flatten().filter_map(Command::held));
        messages.sort_by_key(|m| m.at);
        Some(messages)
    }

    /// Tells the session's clients where it stands again: the messages held for it changed.
    fn tell(&self, session: &str) {
        let presence = self.presence(session);
        self.emit(DesktopEvent::State { session: session.to_string(), presence });
    }

    /// When each busy session's turn started, in ms since the epoch.
    pub fn busy_since(&self) -> HashMap<String, u64> {
        let state = self.state.lock().unwrap();
        state.sessions.iter().filter_map(|(id, p)| Some((id.clone(), p.busy_since?))).collect()
    }

    pub fn presences(&self) -> HashMap<String, DesktopPresence> {
        let state = self.state.lock().unwrap();
        state.sessions.keys().filter_map(|id| Some((id.clone(), state.public(id)?))).collect()
    }

    /// How full the session's context was when its mod last measured it.
    pub fn context(&self, session: &str) -> Option<ContextUsage> {
        self.state.lock().unwrap().contexts.get(session).cloned()
    }

    /// Every permission request still waiting for an answer, with its session.
    pub fn waiting(&self) -> Vec<(String, PermissionAsk)> {
        let state = self.state.lock().unwrap();
        state.pending.values().map(|p| (p.session.clone(), p.ask.clone())).collect()
    }

    /// Permission requests still waiting for an answer in this session.
    pub fn pending(&self, session: &str) -> Vec<PermissionAsk> {
        let state = self.state.lock().unwrap();
        state.pending.values().filter(|p| p.session == session).map(|p| p.ask.clone()).collect()
    }

    /// Whether the session's permission `request_id` waits here for an answer.
    pub fn holds(&self, session: &str, request_id: &str) -> bool {
        self.state.lock().unwrap().pending.get(request_id).is_some_and(|p| p.session == session)
    }

    /// Answers a decision with a client's reply: in Claude Code's terms for a mod, as it is for a
    /// host, whose plugin puts it in its agent's.
    pub fn reply(&self, session: &str, request_id: &str, reply: Reply) -> Result<()> {
        let (ask, hosted) = match self.state.lock().unwrap().pending.get(request_id) {
            Some(pending) if pending.session == session => {
                (pending.ask.clone(), matches!(pending.reply, Responder::Host(_)))
            }
            _ => bail!("this permission request is no longer waiting"),
        };
        if hosted {
            if !ask.ask.takes(&reply) {
                bail!("this decision doesn't take that answer");
            }
            let pending = self.take_pending(session, request_id)?;
            if let Responder::Host(sender) = pending.reply {
                let _ = sender.send(reply);
            }
            return Ok(());
        }
        let verdict = crate::agents::claude::verdict(reply, &ask.tool, &ask.input).map_err(anyhow::Error::msg)?;
        self.act(
            session,
            aeon_proto::DesktopAction::Decide {
                request_id: request_id.to_string(),
                decision: verdict.decision,
                message: verdict.message,
                updated_input: verdict.updated_input,
                updated_permissions: verdict.updated_permissions,
            },
        )
    }

    /// Queues a phone's action for the session's mod, or answers a permission.
    pub fn act(&self, session: &str, action: aeon_proto::DesktopAction) -> Result<()> {
        use aeon_proto::DesktopAction;
        let mut state = self.state.lock().unwrap();
        if let DesktopAction::Decide { request_id, decision, message, updated_input, updated_permissions } = action {
            // Checked before it is taken: a decision named for another session leaves it waiting.
            let Some(pending) = state.pending.get(&request_id).filter(|p| p.session == session) else {
                bail!("this permission request is no longer waiting");
            };
            // A client of before answers in Claude Code's terms: a host's agent takes them as far
            // as they go without Claude's input.
            let reply = match &pending.reply {
                Responder::Mod(_) => None,
                Responder::Host(_) if updated_input.is_some() || updated_permissions.is_some() => {
                    bail!("Update Aeon on this device to answer this")
                }
                Responder::Host(_) => Some(match decision {
                    DesktopDecision::Allow => Reply::Allow,
                    DesktopDecision::Deny => Reply::Deny { message: message.clone() },
                    DesktopDecision::Ask => Reply::Pass,
                }),
            };
            if let Some(reply) = &reply
                && !pending.ask.ask.takes(reply)
            {
                bail!("this decision doesn't take that answer");
            }
            drop(state);
            let pending = self.take_pending(session, &request_id)?;
            match (pending.reply, reply) {
                (Responder::Mod(sender), _) => {
                    let _ = sender.send(Answer { decision, message, updated_input, updated_permissions });
                }
                (Responder::Host(sender), Some(reply)) => {
                    let _ = sender.send(reply);
                }
                (Responder::Host(_), None) => unreachable!("a host's decision is answered with a reply"),
            }
            return Ok(());
        }
        let Some(presence) = state.sessions.get(session).filter(|p| !p.hosted) else {
            bail!("this session is not open in Claude on the Mac");
        };
        if matches!(action, DesktopAction::Compact) && presence.busy {
            bail!("Claude is working in this session: compact it once the turn ends");
        }
        // A mod of before tells no settings, and takes what it doesn't know for a stop.
        if matches!(action, DesktopAction::Override { .. }) && presence.settings.is_none() {
            bail!("this session's model can only be changed where it is open");
        }
        if matches!(action, DesktopAction::SetMode { .. }) && !presence.settings.as_ref().is_some_and(|s| s.sets_mode) {
            bail!("this session's mode can only be changed where it is open");
        }
        state.next_id += 1;
        let id = state.next_id.to_string();
        let command = match action {
            DesktopAction::Message { text, id: phone_id } => {
                if text.trim().is_empty() {
                    bail!("empty message");
                }
                Command::Message { id: phone_id.unwrap_or(id), text, now: false, at: now_ms() }
            }
            DesktopAction::Interrupt => Command::Interrupt { id },
            DesktopAction::Compact => Command::Compact { id },
            DesktopAction::SetMode { mode } => Command::Mode { id, mode },
            DesktopAction::Override { model, effort, title } => Command::Override { id, model, effort, title },
            DesktopAction::Decide { .. } => unreachable!(),
        };
        let held = command.held().is_some();
        state.queues.entry(session.to_string()).or_default().push_back(command);
        drop(state);
        self.wake.notify_waiters();
        if held {
            self.tell(session);
        }
        Ok(())
    }

    /// Takes back a phone's message that still waits for the session's turn to end. False when
    /// there is none such: the mod has it, or never had.
    pub fn withdraw(&self, session: &str, message: &str) -> bool {
        let taken = {
            let mut state = self.state.lock().unwrap();
            let Some(queue) = state.queues.get_mut(session) else { return false };
            let before = queue.len();
            queue.retain(|c| !matches!(c, Command::Message { id, .. } if id == message));
            queue.len() != before
        };
        if taken {
            self.tell(session);
        }
        taken
    }

    /// Other words for a phone's message that still waits; false when there is none such.
    pub fn edit(&self, session: &str, message: &str, words: &str) -> bool {
        let edited = {
            let mut state = self.state.lock().unwrap();
            let Some(queue) = state.queues.get_mut(session) else { return false };
            queue.iter_mut().any(|command| match command {
                Command::Message { id, text, .. } if id == message => {
                    *text = words.to_string();
                    true
                }
                _ => false,
            })
        };
        if edited {
            self.tell(session);
        }
        edited
    }

    /// Sends a phone's message that waits for the turn into the turn under way: false when there
    /// is none such, as the mod has it already. Only a mod that `steers` takes it so.
    pub fn send_now(&self, session: &str, message: &str) -> Result<bool> {
        let mut state = self.state.lock().unwrap();
        let steers = state.sessions.get(session).is_some_and(|p| p.steers);
        let Some(command) = state
            .queues
            .get_mut(session)
            .and_then(|q| q.iter_mut().find(|c| matches!(c, Command::Message { id, .. } if id == message)))
        else {
            return Ok(false);
        };
        if !steers {
            bail!("This session takes messages only between turns");
        }
        if let Command::Message { now, .. } = command {
            *now = true;
        }
        drop(state);
        self.wake.notify_waiters();
        self.tell(session);
        Ok(true)
    }

    /// Pins a session in the desktop app's sidebar, or unpins it, through a mod: the session's own,
    /// when it is open in the app, or else any other's there. Returns once the app has it, with
    /// the app's words when it refused.
    ///
    /// - Parameters:
    ///   - transcript: the session's id, as phones know it.
    ///   - app_id: the app's id of it (`local_…`), for another session's mod to name it by.
    pub async fn pin(&self, transcript: &str, app_id: &str, pinned: bool) -> Result<()> {
        let (tx, rx) = oneshot::channel();
        let id = {
            let mut state = self.state.lock().unwrap();
            let (by, target) = if state.sessions.get(transcript).is_some_and(|p| p.pins) {
                (transcript.to_string(), "self".to_string())
            } else {
                // The one heard from last is the likeliest to be there still.
                let Some((by, _)) = state.sessions.iter().filter(|(_, p)| p.pins).max_by_key(|(_, p)| p.seen()) else {
                    bail!("To pin from here, open any session in Claude on the Mac");
                };
                (by.clone(), app_id.to_string())
            };
            state.next_id += 1;
            let id = state.next_id.to_string();
            state.pins.insert(id.clone(), tx);
            state.queues.entry(by).or_default().push_back(Command::Pin { id: id.clone(), target, pinned });
            id
        };
        self.wake.notify_waiters();
        let answer = tokio::time::timeout(PIN_WAIT, rx).await;
        {
            // Not done by now, it is not done at all: no mod pins it later, unasked.
            let mut state = self.state.lock().unwrap();
            state.pins.remove(&id);
            for queue in state.queues.values_mut() {
                queue.retain(|c| !matches!(c, Command::Pin { id: pin, .. } if *pin == id));
            }
        }
        match answer {
            Ok(Ok(None)) => Ok(()),
            Ok(Ok(Some(error))) => bail!("{error}"),
            _ => bail!("Claude on the Mac didn't answer"),
        }
    }

    /// Nobody uses the Mac and a phone takes pushes.
    pub fn is_away(&self) -> bool {
        self.state.lock().unwrap().away
    }

    /// A phone has the session open.
    pub fn watched(&self, session: &str) -> bool {
        self.state.lock().unwrap().watchers.get(session).copied().unwrap_or(0) > 0
    }

    /// Where decisions go now.
    pub fn route(&self) -> DecisionRoute {
        self.state.lock().unwrap().route
    }

    /// Sends decisions where a phone picked; those held that no phone can answer now go to the
    /// Mac's dialogs.
    pub fn set_route(&self, route: DecisionRoute) {
        let unreachable = {
            let mut state = self.state.lock().unwrap();
            if state.route == route {
                return;
            }
            state.route = route;
            state.unreachable()
        };
        tracing::info!(?route, "decisions route set");
        for session in unreachable {
            self.release_pending(&session);
        }
        self.wake.notify_waiters();
    }

    /// A phone takes push notifications, or none does any more.
    pub fn set_pushes(&self, pushes: bool) {
        let unreachable = {
            let mut state = self.state.lock().unwrap();
            if state.pushes == pushes {
                return;
            }
            state.pushes = pushes;
            state.unreachable()
        };
        for session in unreachable {
            self.release_pending(&session);
        }
        self.wake.notify_waiters();
    }

    /// Nobody uses the Mac and a phone takes pushes, or no longer. Back at the Mac, decisions no
    /// phone has open go to its dialogs, whatever the route: the person is there.
    pub fn set_away(&self, away: bool) {
        let unwatched: Vec<String> = {
            let mut state = self.state.lock().unwrap();
            if state.away == away {
                return;
            }
            state.away = away;
            let mut sessions: Vec<String> = state.pending.values().map(|p| p.session.clone()).collect();
            sessions.sort();
            sessions.dedup();
            sessions.into_iter().filter(|s| !state.open(s)).collect()
        };
        tracing::info!(
            away,
            "this computer is {}",
            if away { "left alone: decisions go to phones" } else { "in use again" }
        );
        if !away {
            for session in unwatched {
                self.release_pending(&session);
            }
        }
        // The mods hear it at once: their polls return with the new `watched`.
        self.wake.notify_waiters();
    }

    /// Marks a phone as watching the session until the guard drops.
    pub fn watch(self: &Arc<Self>, session: &str) -> WatchGuard {
        let first = {
            let mut state = self.state.lock().unwrap();
            state.left.remove(session);
            let count = state.watchers.entry(session.to_string()).or_default();
            *count += 1;
            *count == 1
        };
        if first {
            self.wake.notify_waiters();
        }
        WatchGuard { desktop: self.clone(), session: session.to_string(), on_purpose: false }
    }

    /// Drops sessions whose mod stopped polling, permissions whose mod stopped asking for them, and
    /// gives up on phones that left a session and didn't come back.
    pub fn sweep(&self) {
        let forgotten: Vec<(String, String)> = {
            let mut state = self.state.lock().unwrap();
            let now = Instant::now();
            let ids: Vec<String> = state.parked.iter().filter(|(_, p)| now > p.due).map(|(id, _)| id.clone()).collect();
            // One answered meanwhile (the turn ended, a phone decided) is told already.
            ids.into_iter()
                .filter_map(|id| {
                    let parked = state.parked.remove(&id)?;
                    state.pending.remove(&id)?;
                    Some((parked.session, id))
                })
                .collect()
        };
        for (session, request_id) in forgotten {
            tracing::info!(%session, %request_id, "desktop permission no longer waited for");
            self.emit(DesktopEvent::Resolved { session, request_id });
        }
        let lapsed = {
            let mut state = self.state.lock().unwrap();
            let before = state.left.len();
            state.left.retain(|_, at| at.elapsed() < LINGER);
            (state.left.len() < before).then(|| state.unreachable())
        };
        if let Some(unreachable) = lapsed {
            for session in unreachable {
                self.release_pending(&session);
            }
            // The mods hear that their decisions are theirs again.
            self.wake.notify_waiters();
        }
        let (gone, led_anew) = {
            let mut state = self.state.lock().unwrap();
            let mut gone = Vec::new();
            let mut led_anew = false;
            for (id, p) in state.sessions.iter_mut().filter(|(_, p)| !p.hosted) {
                let led_by = p.leading().map(str::to_string);
                p.instances.retain(|_, this| this.alive());
                if p.instances.is_empty() {
                    gone.push(id.clone());
                } else if p.leading() != led_by.as_deref() {
                    tracing::info!(session = %id, "desktop session closed in the process that led it");
                    led_anew = true;
                }
            }
            for id in &gone {
                state.sessions.remove(id);
                state.queues.remove(id);
            }
            (gone, led_anew)
        };
        if led_anew {
            // The process that leads now polls again at once, to tell its state and take commands.
            self.wake.notify_waiters();
        }
        for session in gone {
            tracing::info!(%session, "desktop session closed");
            self.abandon_pending(&session);
            self.emit(DesktopEvent::State { session, presence: None });
        }
    }

    /// Hands the session's permissions held for a phone alone back to the Mac, which no phone can
    /// answer now; those held beside the Mac's dialog stay for a phone that comes.
    fn release_pending(&self, session: &str) {
        self.answer_pending(session, |p| !p.beside, Responder::pass);
    }

    /// Hands back every permission of the session still held: its turn or the session ended.
    pub fn abandon(&self, session: &str) {
        self.abandon_pending(session);
    }

    fn abandon_pending(&self, session: &str) {
        self.answer_pending(session, |_| true, Responder::drop_out);
    }

    /// Withdraws what was held beside the Mac's dialog for this call: the dialog was answered.
    fn settle(&self, session: &str, tool_use_id: &str) {
        self.answer_pending(session, |p| p.ask.tool_use_id.as_deref() == Some(tool_use_id), Responder::drop_out);
    }

    /// Takes a held decision out, telling the clients that it no longer waits.
    fn take_pending(&self, session: &str, request_id: &str) -> Result<Pending> {
        let pending = self.change_pending(session, |state| {
            if !state.pending.get(request_id).is_some_and(|p| p.session == session) {
                bail!("this permission request is no longer waiting");
            }
            Ok(state.pending.remove(request_id).expect("checked above"))
        })?;
        self.emit(DesktopEvent::Resolved { session: session.to_string(), request_id: request_id.to_string() });
        Ok(pending)
    }

    /// Ends the session's held permissions that `which` picks, each told with `tell`.
    fn answer_pending(&self, session: &str, which: impl Fn(&Pending) -> bool, tell: fn(Responder)) {
        let released: Vec<(String, Pending)> = self.change_pending(session, |state| {
            let ids: Vec<String> = state
                .pending
                .iter()
                .filter(|(_, p)| p.session == session && which(p))
                .map(|(id, _)| id.clone())
                .collect();
            ids.into_iter().filter_map(|id| state.pending.remove(&id).map(|p| (id, p))).collect()
        });
        for (request_id, pending) in released {
            tell(pending.reply);
            self.emit(DesktopEvent::Resolved { session: session.to_string(), request_id });
        }
    }

    /// Changes the decisions held for the session, and tells its clients when that changed what
    /// it waits on (`State::public`).
    fn change_pending<T>(&self, session: &str, change: impl FnOnce(&mut State) -> T) -> T {
        let (out, changed) = {
            let mut state = self.state.lock().unwrap();
            let before = state.public(session);
            let out = change(&mut state);
            let after = state.public(session);
            (out, (after != before).then_some(after))
        };
        if let Some(presence) = changed {
            self.emit(DesktopEvent::State { session: session.to_string(), presence });
        }
        out
    }

    // MARK: Requests from the mod

    /// Notes the session as open in the mod's process, then holds the poll until there is something
    /// for that mod. Commands go only to the process that leads.
    async fn poll(self: &Arc<Self>, poll: PollBody) -> Value {
        let instance = poll.instance.clone().unwrap_or_default();
        let (changed, leads) = {
            let mut state = self.state.lock().unwrap();
            let opened = !state.sessions.contains_key(&poll.session);
            if opened {
                tracing::info!(session = %poll.session, cwd = ?poll.cwd, compacts = poll.compacts, "desktop session opened");
            }
            let presence = state.sessions.entry(poll.session.clone()).or_default();
            let before = (!opened).then(|| presence.public());
            let led_by = presence.leading().map(str::to_string);
            if !opened && !presence.instances.contains_key(&instance) {
                let processes = presence.instances.len() + 1;
                tracing::info!(session = %poll.session, processes, "desktop session open in another process too");
            }
            let this = presence.instances.entry(instance.clone()).or_insert_with(Instance::new);
            this.held += 1;
            this.seen = Instant::now();
            this.active_at = this.active_at.max(poll.active_at.unwrap_or(0));
            let leads = presence.leads(&instance);
            if leads {
                if led_by.is_some_and(|led| led != instance) {
                    tracing::info!(session = %poll.session, "desktop session led by another of its processes");
                }
                presence.compacts |= poll.compacts;
                presence.pins = poll.pins;
                presence.steers = poll.steers;
                presence.waiting_for = poll.waiting_for;
                presence.surface = poll.surface;
                presence.set_busy(poll.busy);
            }
            let after = presence.public();
            ((before.as_ref() != Some(&after)).then_some(after), leads)
        };
        let _held = HeldPoll { desktop: self.clone(), session: poll.session.clone(), instance: instance.clone() };
        if let Some(presence) = changed {
            self.emit(DesktopEvent::State { session: poll.session.clone(), presence: Some(presence) });
        }

        let deadline = tokio::time::Instant::now() + Duration::from_millis(poll.wait_ms.unwrap_or(0)).min(MAX_WAIT);
        loop {
            // Listening before looking, so a wake between the two is not missed.
            let woken = self.wake.notified();
            tokio::pin!(woken);
            woken.as_mut().enable();
            {
                let state = self.state.lock().unwrap();
                let queued = leads && state.has_deliverable(&poll.session);
                let watched = state.reachable(&poll.session);
                // A process that came to lead, or stopped, polls again at once: the session's state
                // is the one that leads, which tells it in its poll.
                if queued || poll.watched != Some(watched) || state.leads(&poll.session, &instance) != leads {
                    break;
                }
            }
            if tokio::time::timeout_at(deadline, woken).await.is_err() {
                break;
            }
        }

        let (commands, watched) = {
            let mut state = self.state.lock().unwrap();
            // "Watched" to the mod: its decisions come here, for a phone.
            let watched = state.reachable(&poll.session);
            // Only to one that led as this poll came, so that what it said of its turn counts.
            let commands = if leads && state.leads(&poll.session, &instance) {
                state.take_deliverable(&poll.session)
            } else {
                Vec::new()
            };
            (commands, watched)
        };
        if commands.iter().any(|c| c.held().is_some()) {
            self.tell(&poll.session);
        }
        json!({ "commands": commands, "watched": watched })
    }

    fn event(&self, event: EventBody) {
        match event.kind.as_str() {
            "turn_start" | "turn_complete" => {
                let busy = event.kind == "turn_start";
                let instance = event.instance.unwrap_or_default();
                let (presence, came_to_lead) = {
                    let mut state = self.state.lock().unwrap();
                    let Some(p) = state.sessions.get_mut(&event.session) else { return };
                    let led = p.leads(&instance);
                    let this = p.instances.entry(instance.clone()).or_insert_with(Instance::new);
                    this.seen = Instant::now();
                    if busy {
                        // Someone works there, or Claude on what they left it: that process leads.
                        this.active_at = this.active_at.max(now_ms());
                    }
                    // A turn in a process that doesn't lead says nothing of the one that does.
                    if !p.leads(&instance) {
                        return;
                    }
                    p.set_busy(busy);
                    if !busy {
                        // A compaction ends before its turn does: a word of its end that was lost
                        // must not leave the phones waiting on it.
                        p.compacting_since = None;
                    }
                    (p.public(), !led)
                };
                if came_to_lead {
                    tracing::info!(session = %event.session, "desktop session led by another of its processes");
                    // The one that led stops taking commands, and this one tells its state.
                    self.wake.notify_waiters();
                }
                if !busy {
                    // A permission still held when the turn ended was abandoned (Stop at the Mac).
                    self.abandon_pending(&event.session);
                    // Messages that waited for the turn may go.
                    self.wake.notify_waiters();
                }
                self.emit(DesktopEvent::State { session: event.session, presence: Some(presence) });
            }
            "end" => {
                let instance = event.instance.unwrap_or_default();
                // None while the session stays open in another process.
                let closed = {
                    let mut state = self.state.lock().unwrap();
                    let elsewhere = state.sessions.get_mut(&event.session).is_some_and(|p| {
                        p.instances.remove(&instance);
                        !p.instances.is_empty()
                    });
                    (!elsewhere).then(|| {
                        state.queues.remove(&event.session);
                        state.sessions.remove(&event.session).is_some()
                    })
                };
                match closed {
                    Some(existed) => {
                        self.abandon_pending(&event.session);
                        if existed {
                            self.emit(DesktopEvent::State { session: event.session, presence: None });
                        }
                    }
                    // Another process may lead now: its poll comes back to tell its state.
                    None => self.wake.notify_waiters(),
                }
            }
            "compact_start" | "compact_end" => {
                let instance = event.instance.unwrap_or_default();
                let presence = {
                    let mut state = self.state.lock().unwrap();
                    let Some(p) = state.sessions.get_mut(&event.session) else { return };
                    if !p.leads(&instance) {
                        return;
                    }
                    let since = (event.kind == "compact_start").then(|| p.compacting_since.unwrap_or_else(now_ms));
                    if p.compacting_since == since {
                        return;
                    }
                    p.compacting_since = since;
                    if let Some(this) = p.instances.get_mut(&instance) {
                        this.seen = Instant::now();
                    }
                    p.public()
                };
                self.emit(DesktopEvent::State { session: event.session, presence: Some(presence) });
            }
            "compacted" => {
                if let Some(error) = &event.error {
                    tracing::info!(session = %event.session, %error, "desktop session not compacted");
                }
                self.emit(DesktopEvent::Compacted { session: event.session, error: event.error });
            }
            "refused" => {
                let error = event.error.unwrap_or_else(|| "the mod gave no reason".into());
                tracing::info!(session = %event.session, %error, "desktop session settings not changed");
                self.emit(DesktopEvent::Refused { session: event.session, error });
            }
            "pinned" => {
                if let Some(error) = &event.error {
                    tracing::info!(by = %event.session, %error, "sidebar pin not changed");
                }
                let waiting = event.id.and_then(|id| self.state.lock().unwrap().pins.remove(&id));
                if let Some(reply) = waiting {
                    let _ = reply.send(event.error);
                }
            }
            "settled" => {
                if let Some(tool_use_id) = &event.id {
                    self.settle(&event.session, tool_use_id);
                }
            }
            "state" => {
                let instance = event.instance.unwrap_or_default();
                let presence = {
                    let mut state = self.state.lock().unwrap();
                    let Some(p) = state.sessions.get_mut(&event.session) else { return };
                    if !p.leads(&instance) || p.waiting_for == event.waiting_for {
                        return;
                    }
                    p.waiting_for = event.waiting_for;
                    p.public()
                };
                self.emit(DesktopEvent::State { session: event.session, presence: Some(presence) });
            }
            other => tracing::debug!(kind = other, "unknown desktop event"),
        }
    }

    /// Keeps what the mod measured, and tells the phones following the session when it changed.
    /// What a process that doesn't lead measured is its own context, not the one phones drive.
    fn measure(&self, body: ContextBody) {
        let (changed, learned) = {
            let mut state = self.state.lock().unwrap();
            if !state.heeds(&body.session, body.instance.as_deref().unwrap_or_default()) {
                return;
            }
            let changed = state.contexts.get(&body.session) != Some(&body.context);
            state.contexts.insert(body.session.clone(), body.context.clone());
            // A mod that measures the context compacts it too.
            let learned = state.sessions.get_mut(&body.session).filter(|p| !p.compacts).map(|p| {
                p.compacts = true;
                p.public()
            });
            (changed, learned)
        };
        if let Some(presence) = learned {
            self.emit(DesktopEvent::State { session: body.session.clone(), presence: Some(presence) });
        }
        if changed {
            self.emit(DesktopEvent::Context { session: body.session, context: body.context });
        }
    }

    /// Keeps the session's mode, model and effort as its mod read them, and tells the phones
    /// following the session when they changed. False for a session not open yet (the mod told
    /// them before its first poll came), and from a process that doesn't lead: it tells them
    /// again, and once it leads they count.
    fn settings(&self, body: SettingsBody) -> bool {
        let presence = {
            let mut state = self.state.lock().unwrap();
            let Some(p) = state.sessions.get_mut(&body.session) else { return false };
            if !p.hosted && !p.leads(body.instance.as_deref().unwrap_or_default()) {
                return false;
            }
            if p.settings.as_ref() == Some(&body.settings) {
                return true;
            }
            tracing::info!(session = %body.session, settings = ?body.settings, "desktop session settings");
            p.settings = Some(body.settings);
            p.public()
        };
        self.emit(DesktopEvent::State { session: body.session, presence: Some(presence) });
        true
    }

    /// Holds the permission for a phone, with how long it may wait; `None` when no phone has the
    /// session open and the Mac is in use, unless it is held beside the Mac's dialog.
    fn hold_permission(
        self: &Arc<Self>,
        body: PermissionBody,
    ) -> Option<(oneshot::Receiver<Answer>, PendingGuard, Duration)> {
        let (tx, rx) = oneshot::channel();
        let (ask, wait) = {
            let mut state = self.state.lock().unwrap();
            if !body.beside && !state.reachable(&body.session) {
                return None;
            }
            // Left alone, the Mac's dialog has nobody to answer it, and beside it the dialog takes
            // its own answer: wait as long as the mod does.
            let wait = if state.away || body.beside {
                body.wait_ms.map(Duration::from_millis).unwrap_or(PERMISSION_WAIT).clamp(PERMISSION_WAIT, AWAY_WAIT)
            } else {
                PERMISSION_WAIT
            };
            state.next_id += 1;
            let tool = crate::agents::claude::tool(&body.tool_name, &body.input);
            let ask = PermissionAsk {
                request_id: format!("desktop-{}", state.next_id),
                ask: crate::agents::claude::ask(&tool),
                tool,
                tool_name: body.tool_name,
                input: body.input,
                tool_use_id: body.tool_use_id,
                description: None,
                parent_call: None,
                asked_at_ms: now_ms(),
            };
            state.pending.insert(
                ask.request_id.clone(),
                Pending {
                    session: body.session.clone(),
                    ask: ask.clone(),
                    beside: body.beside,
                    reply: Responder::Mod(tx),
                },
            );
            (ask, wait)
        };
        let guard = PendingGuard {
            desktop: self.clone(),
            session: body.session.clone(),
            request_id: ask.request_id.clone(),
            armed: true,
        };
        tracing::info!(session = %body.session, tool = %ask.tool_name, wait_s = wait.as_secs(), beside = body.beside, "desktop permission held for a phone");
        self.emit(DesktopEvent::Permission { session: body.session, ask, calls: !body.beside });
        Some((rx, guard, wait))
    }

    /// Keeps a held permission between two requests of its mod, which asks again within
    /// `RESUME_WAIT`.
    fn park(&self, mut guard: PendingGuard, answer: oneshot::Receiver<Answer>, deadline: tokio::time::Instant) {
        guard.armed = false;
        let parked = Parked { session: guard.session.clone(), answer, deadline, due: Instant::now() + RESUME_WAIT };
        self.state.lock().unwrap().parked.insert(guard.request_id.clone(), parked);
    }

    /// A parked permission its mod asks for again, with how long it may still wait; none when it
    /// isn't parked for this session.
    fn unpark(
        self: &Arc<Self>,
        session: &str,
        request_id: &str,
    ) -> Option<(oneshot::Receiver<Answer>, PendingGuard, tokio::time::Instant)> {
        let mut state = self.state.lock().unwrap();
        if state.parked.get(request_id)?.session != session {
            return None;
        }
        let parked = state.parked.remove(request_id)?;
        let guard = PendingGuard {
            desktop: self.clone(),
            session: parked.session,
            request_id: request_id.to_string(),
            armed: true,
        };
        Some((parked.answer, guard, parked.deadline))
    }

    // MARK: Sessions of an agent's host

    /// Says what a session of an agent's host is doing, or that it closed (none). The host drives
    /// it, so it stays open until the host says otherwise; clients following it hear the change.
    pub fn host_state(
        &self,
        session: &str,
        presence: Option<DesktopPresence>,
        busy_since: Option<u64>,
        host_queue: Option<Vec<HeldMessage>>,
    ) {
        let changed = {
            let mut state = self.state.lock().unwrap();
            match presence {
                None => match state.sessions.get(session) {
                    Some(p) if p.hosted => {
                        state.sessions.remove(session);
                        Some(None)
                    }
                    _ => None,
                },
                Some(presence) => {
                    let known = state.sessions.get(session).filter(|p| p.hosted);
                    let before = known.and_then(|_| state.public(session));
                    let queue_changed = known.and_then(|p| p.host_queue.as_ref()) != host_queue.as_ref();
                    let busy_since =
                        presence.busy.then(|| busy_since.or(known.and_then(|p| p.busy_since)).unwrap_or_else(now_ms));
                    state.sessions.insert(
                        session.to_string(),
                        Presence {
                            instances: HashMap::new(),
                            surface: presence.surface.clone(),
                            busy: presence.busy,
                            busy_since,
                            hosted: true,
                            compacts: presence.compacts,
                            settings: presence.settings.clone(),
                            pins: false,
                            compacting_since: presence.compacting_since,
                            steers: presence.steers,
                            hook_control: presence.hook_control,
                            waiting_for: presence.waiting_for,
                            given: Vec::new(),
                            host_queue,
                        },
                    );
                    let after = state.public(session);
                    (queue_changed || after != before).then_some(after)
                }
            }
        };
        let Some(presence) = changed else { return };
        if presence.is_none() {
            self.abandon_pending(session);
        }
        self.emit(DesktopEvent::State { session: session.to_string(), presence });
    }

    /// Holds a host's decision for a phone. None when it waits for the daemon alone and no phone
    /// can have it now: the agent's window takes it. The receiver hears the reply, or `Pass` once
    /// no phone can answer it; dropped, the decision ended otherwise.
    pub fn hold(&self, session: &str, ask: PermissionAsk, beside: bool) -> Option<oneshot::Receiver<Reply>> {
        let (tx, rx) = oneshot::channel();
        let calls = self.change_pending(session, |state| {
            if !beside && !state.reachable(session) {
                return None;
            }
            // Beside the agent's window, its person may answer: phones are called only by the
            // route, or while nobody is at the Mac.
            let calls = !beside || state.away || (state.route == DecisionRoute::Phone && state.pushes);
            let pending =
                Pending { session: session.to_string(), ask: ask.clone(), beside, reply: Responder::Host(tx) };
            state.pending.insert(ask.request_id.clone(), pending);
            Some(calls)
        })?;
        tracing::info!(session, tool = %ask.tool_name, beside, "host's decision held for a phone");
        self.emit(DesktopEvent::Permission { session: session.to_string(), ask, calls });
        Some(rx)
    }

    /// Keeps how full a session of a host's is, and tells the clients following it when it changed.
    pub fn host_context(&self, session: &str, context: ContextUsage) {
        {
            let mut state = self.state.lock().unwrap();
            if state.contexts.get(session) == Some(&context) {
                return;
            }
            state.contexts.insert(session.to_string(), context.clone());
        }
        self.emit(DesktopEvent::Context { session: session.to_string(), context });
    }

    /// Leaves a host's decision to the agent's window: no phone answered it in time.
    pub fn pass(&self, session: &str, request_id: &str) {
        if let Ok(pending) = self.take_pending(session, request_id) {
            pending.reply.pass();
        }
    }

    /// A host's decision ended without a phone's reply: answered at the agent's window, withdrawn,
    /// or its turn ended.
    pub fn settled(&self, session: &str, request_id: &str) {
        if let Ok(pending) = self.take_pending(session, request_id) {
            pending.reply.drop_out();
        }
    }
}

impl Presence {
    /// The process phones' commands go to: the one where the session was opened or had a turn
    /// last. Of two at the same moment, the one whose id sorts last, so that it stays one.
    fn leading(&self) -> Option<&str> {
        self.instances
            .iter()
            .max_by(|a, b| a.1.active_at.cmp(&b.1.active_at).then_with(|| a.0.cmp(b.0)))
            .map(|(id, _)| id.as_str())
    }

    fn leads(&self, instance: &str) -> bool {
        self.leading() == Some(instance)
    }

    /// When its mod was last heard from, in any of its processes.
    fn seen(&self) -> Option<Instant> {
        self.instances.values().map(|i| i.seen).max()
    }

    fn set_busy(&mut self, busy: bool) {
        if busy && !self.busy {
            self.busy_since = Some(now_ms());
        } else if !busy {
            self.busy_since = None;
            self.given.clear();
        }
        self.busy = busy;
    }

    fn public(&self) -> DesktopPresence {
        DesktopPresence {
            surface: self.surface.clone(),
            busy: self.busy,
            compacts: self.compacts,
            settings: self.settings.clone(),
            compacting_since: self.compacting_since,
            steers: self.steers,
            hook_control: self.hook_control,
            waiting_for: self.waiting_for.clone(),
        }
    }
}

pub struct WatchGuard {
    desktop: Arc<Desktop>,
    session: String,
    /// The phone stopped watching rather than lost the session: it won't be back for what waits.
    on_purpose: bool,
}

impl WatchGuard {
    /// Stops watching on purpose (a window no longer in front): if it was the last phone, the
    /// session's decisions go to the Mac at once, without waiting for it to come back.
    pub fn stop(mut self) {
        self.on_purpose = true;
    }
}

impl Drop for WatchGuard {
    fn drop(&mut self) {
        let (last, reachable) = {
            let mut state = self.desktop.state.lock().unwrap();
            let count = state.watchers.entry(self.session.clone()).or_default();
            *count = count.saturating_sub(1);
            let last = *count == 0;
            if last {
                state.watchers.remove(&self.session);
                if !self.on_purpose {
                    state.left.insert(self.session.clone(), Instant::now());
                }
            }
            (last, state.reachable(&self.session))
        };
        if last {
            // Nobody left to answer on a phone: the Mac asks.
            if !reachable {
                self.desktop.release_pending(&self.session);
            }
            self.desktop.wake.notify_waiters();
        }
    }
}

/// A poll being held: the session counts as open in its process meanwhile, and for a moment after.
struct HeldPoll {
    desktop: Arc<Desktop>,
    session: String,
    instance: String,
}

impl Drop for HeldPoll {
    fn drop(&mut self) {
        let mut state = self.desktop.state.lock().unwrap();
        if let Some(this) = state.sessions.get_mut(&self.session).and_then(|p| p.instances.get_mut(&self.instance)) {
            this.held = this.held.saturating_sub(1);
            this.seen = Instant::now();
        }
    }
}

/// Forgets a held permission whose mod stopped waiting (its request dropped), unless it is parked
/// for the mod's next request.
struct PendingGuard {
    desktop: Arc<Desktop>,
    session: String,
    request_id: String,
    armed: bool,
}

impl Drop for PendingGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let removed = self.desktop.state.lock().unwrap().pending.remove(&self.request_id).is_some();
        if removed {
            self.desktop
                .emit(DesktopEvent::Resolved { session: self.session.clone(), request_id: self.request_id.clone() });
        }
    }
}

#[derive(Deserialize)]
struct PollBody {
    session: String,
    cwd: Option<String>,
    surface: Option<String>,
    #[serde(default)]
    busy: bool,
    /// Whether a phone watches, as the mod last heard: the poll returns once that changes.
    #[serde(default)]
    watched: Option<bool>,
    /// How long the poll may be held; none answers at once.
    #[serde(default)]
    wait_ms: Option<u64>,
    /// The mod compacts for a phone. A mod of before says nothing, and takes `compact` for a
    /// stop: in a session between turns, nothing at all.
    #[serde(default)]
    compacts: bool,
    /// The mod pins sessions in the desktop app's sidebar: it is in that app, and knows `pin`.
    #[serde(default)]
    pins: bool,
    /// The mod puts a message with `now` into the running turn.
    #[serde(default)]
    steers: bool,
    /// What the session waits on at the Mac, as the mod last heard; none while it doesn't.
    #[serde(default)]
    waiting_for: Option<String>,
    /// The process the mod is in, by the id it drew; a mod of before doesn't say.
    #[serde(default)]
    instance: Option<String>,
    /// When the session was last opened or had a turn in that process, in ms since the epoch.
    #[serde(default)]
    active_at: Option<u64>,
}

#[derive(Deserialize)]
struct LimitsBody {
    windows: Vec<aeon_proto::LimitWindow>,
}

#[derive(Deserialize)]
struct EventBody {
    session: String,
    kind: String,
    /// The command it answers, a `pin`'s; for `settled`, the call whose dialog was answered.
    #[serde(default)]
    id: Option<String>,
    /// Why a compaction, a change of the settings or a pin did not happen.
    #[serde(default)]
    error: Option<String>,
    /// For `state`: what the session waits on at the Mac now; none once it doesn't.
    #[serde(default)]
    waiting_for: Option<String>,
    /// The process it happened in, as in the poll.
    #[serde(default)]
    instance: Option<String>,
}

#[derive(Deserialize)]
struct SettingsBody {
    session: String,
    /// The process they are of, as in the poll.
    #[serde(default)]
    instance: Option<String>,
    #[serde(flatten)]
    settings: DesktopSettings,
}

#[derive(Deserialize)]
struct ContextBody {
    session: String,
    /// The process it was measured in, as in the poll.
    #[serde(default)]
    instance: Option<String>,
    #[serde(flatten)]
    context: ContextUsage,
}

/// What a session on the Mac can run: `$.command.list()`.
#[derive(Deserialize)]
struct CommandsBody {
    cwd: String,
    commands: Vec<crate::commands::Command>,
}

#[derive(Deserialize)]
struct PermissionBody {
    session: String,
    /// The tool asked about; none when the mod asks again for one held (`resume`).
    #[serde(default)]
    tool_name: String,
    #[serde(default)]
    input: Value,
    tool_use_id: Option<String>,
    /// How long the mod waits for the answer; older mods don't say, and wait three minutes.
    #[serde(default)]
    wait_ms: Option<u64>,
    /// The session's own dialog is up too, and the person at the Mac may answer there first.
    #[serde(default)]
    beside: bool,
    /// How long this request may be held, short of the answer: then it is `pending`. Older mods
    /// don't say, and a request is held until the answer.
    #[serde(default)]
    hold_ms: Option<u64>,
    /// The permission held for an earlier request, by the id `pending` gave.
    #[serde(default)]
    resume: Option<String>,
}

// MARK: HTTP over the Unix socket

pub async fn serve(desktop: Arc<Desktop>, limits: Arc<Limits>, commands: Arc<Commands>, path: PathBuf) -> Result<()> {
    // Only this daemon (it holds the home's lock) uses this path: a file there is stale.
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).with_context(|| format!("binding {}", path.display()))?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    // The socket file is ours, so its owner is this process's user.
    let uid = {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(&path).ok().map(|m| m.uid())
    };

    let sweeper = desktop.clone();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        loop {
            tick.tick().await;
            sweeper.sweep();
        }
    });

    loop {
        let (stream, _) = listener.accept().await?;
        if let (Ok(cred), Some(uid)) = (stream.peer_cred(), uid)
            && cred.uid() != uid
        {
            tracing::warn!(peer_uid = cred.uid(), "bridge: refused another user's process");
            continue;
        }
        let desktop = desktop.clone();
        let limits = limits.clone();
        let commands = commands.clone();
        tokio::spawn(async move {
            let service = service_fn(move |req| handle(desktop.clone(), limits.clone(), commands.clone(), req));
            if let Err(e) = http1::Builder::new().serve_connection(TokioIo::new(stream), service).await {
                tracing::debug!("bridge connection: {e:#}");
            }
        });
    }
}

async fn handle(
    desktop: Arc<Desktop>,
    limits: Arc<Limits>,
    commands: Arc<Commands>,
    req: Request<Incoming>,
) -> Result<Response<Full<Bytes>>, Infallible> {
    if req.method() != Method::POST {
        return Ok(reply(StatusCode::METHOD_NOT_ALLOWED, json!({ "error": "POST only" })));
    }
    let path = req.uri().path().to_string();
    let body = match Limited::new(req.into_body(), MAX_BODY).collect().await {
        Ok(collected) => collected.to_bytes(),
        Err(_) => return Ok(reply(StatusCode::PAYLOAD_TOO_LARGE, json!({ "error": "body too large" }))),
    };
    let answer = match path.as_str() {
        "/v1/poll" => match parse::<PollBody>(&body) {
            Ok(b) => Ok(desktop.poll(b).await),
            Err(e) => Err(e),
        },
        "/v1/limits" => parse::<LimitsBody>(&body).map(|b| {
            limits.observe(b.windows);
            json!({})
        }),
        "/v1/event" => parse(&body).map(|b| {
            desktop.event(b);
            json!({})
        }),
        "/v1/context" => parse(&body).map(|b| {
            desktop.measure(b);
            json!({})
        }),
        "/v1/settings" => parse(&body).map(|b| json!({ "known": desktop.settings(b) })),
        "/v1/commands" => parse::<CommandsBody>(&body).map(|b| {
            commands.observe(&b.cwd, b.commands);
            json!({})
        }),
        "/v1/permission" => match parse::<PermissionBody>(&body) {
            Ok(b) => Ok(permission(&desktop, b).await),
            Err(e) => Err(e),
        },
        _ => return Ok(reply(StatusCode::NOT_FOUND, json!({ "error": "not found" }))),
    };
    Ok(match answer {
        Ok(value) => reply(StatusCode::OK, value),
        Err(e) => reply(StatusCode::BAD_REQUEST, json!({ "error": format!("{e:#}") })),
    })
}

async fn permission(desktop: &Arc<Desktop>, body: PermissionBody) -> Value {
    let hold = body.hold_ms.map(|ms| Duration::from_millis(ms).min(MAX_WAIT));
    let held = match &body.resume {
        Some(request_id) => desktop.unpark(&body.session, request_id),
        None => {
            if body.tool_name.is_empty() {
                return json!({ "decision": DesktopDecision::Ask });
            }
            desktop
                .hold_permission(body)
                .map(|(answer, guard, wait)| (answer, guard, tokio::time::Instant::now() + wait))
        }
    };
    let Some((mut answer, guard, deadline)) = held else {
        return json!({ "decision": DesktopDecision::Ask });
    };
    // Dropped with this future when the mod stops waiting (its connection closed). A phone that
    // doesn't answer in time leaves it to the Mac, whose person may be waiting on the dialog.
    let until = hold.map_or(deadline, |hold| deadline.min(tokio::time::Instant::now() + hold));
    let answer = match tokio::time::timeout_at(until, &mut answer).await {
        Ok(Ok(answer)) => answer,
        Err(_) if until < deadline => {
            let request_id = guard.request_id.clone();
            desktop.park(guard, answer, deadline);
            return json!({ "pending": request_id });
        }
        _ => Answer::ask(),
    };
    drop(guard);
    let mut reply = json!({ "decision": answer.decision, "message": answer.message });
    if let Some(input) = answer.updated_input {
        reply["updated_input"] = input;
    }
    if let Some(updates) = answer.updated_permissions {
        reply["updated_permissions"] = updates;
    }
    reply
}

fn parse<T: serde::de::DeserializeOwned>(body: &[u8]) -> Result<T> {
    serde_json::from_slice(body).context("bad request body")
}

fn reply(status: StatusCode, value: Value) -> Response<Full<Bytes>> {
    Response::builder()
        .status(status)
        .header("content-type", "application/json")
        .body(Full::new(Bytes::from(value.to_string())))
        .expect("static response parts")
}

#[cfg(test)]
mod tests {
    use super::*;
    use aeon_proto::DesktopAction;
    use aeon_proto::decision::Reply;

    async fn poll(desktop: &Arc<Desktop>, session: &str, busy: bool) -> Value {
        desktop
            .poll(PollBody {
                session: session.into(),
                cwd: None,
                surface: Some("desktop".into()),
                busy,
                watched: None,
                wait_ms: None,
                compacts: false,
                pins: false,
                steers: false,
                waiting_for: None,
                instance: None,
                active_at: None,
            })
            .await
    }

    #[tokio::test]
    async fn messages_wait_for_the_next_poll() {
        let desktop = Arc::new(Desktop::default());
        assert!(desktop.act("s", DesktopAction::Message { text: "hi".into(), id: None }).is_err(), "not open yet");
        poll(&desktop, "s", false).await;
        desktop.act("s", DesktopAction::Message { text: "hi".into(), id: None }).unwrap();
        desktop.act("s", DesktopAction::Interrupt).unwrap();
        let answer = poll(&desktop, "s", false).await;
        assert_eq!(answer["commands"][0]["kind"], "message");
        assert_eq!(answer["commands"][0]["text"], "hi");
        assert_eq!(answer["commands"][1]["kind"], "interrupt");
        assert_eq!(poll(&desktop, "s", false).await["commands"].as_array().unwrap().len(), 0);
    }

    /// A poll of the session `s` from one of the processes it is open in, which says when the
    /// session was opened or had a turn there. Held up to `wait_ms`, as no phone watches.
    async fn poll_in(desktop: &Arc<Desktop>, instance: &str, active_at: u64, busy: bool, wait_ms: u64) -> Value {
        desktop
            .poll(PollBody {
                session: "s".into(),
                cwd: None,
                surface: Some("terminal".into()),
                busy,
                watched: Some(false),
                wait_ms: Some(wait_ms),
                compacts: false,
                pins: false,
                steers: false,
                waiting_for: None,
                instance: Some(instance.into()),
                active_at: Some(active_at),
            })
            .await
    }

    fn event_in(desktop: &Desktop, instance: &str, kind: &str) {
        desktop.event(EventBody {
            session: "s".into(),
            kind: kind.into(),
            id: None,
            error: None,
            waiting_for: None,
            instance: Some(instance.into()),
        });
    }

    fn kinds(answer: &Value) -> Vec<&str> {
        answer["commands"].as_array().unwrap().iter().map(|c| c["kind"].as_str().unwrap()).collect()
    }

    #[tokio::test]
    async fn a_session_open_in_two_processes_takes_commands_in_the_one_used_last() {
        let desktop = Arc::new(Desktop::default());
        // The desktop app opened it over SSH yesterday; a terminal resumed it this morning.
        poll_in(&desktop, "app", 1_000, false, 0).await;
        poll_in(&desktop, "terminal", 2_000, false, 0).await;
        desktop.act("s", DesktopAction::Message { text: "status?".into(), id: None }).unwrap();
        assert!(kinds(&poll_in(&desktop, "app", 1_000, false, 0).await).is_empty());
        assert_eq!(kinds(&poll_in(&desktop, "terminal", 2_000, false, 0).await), ["message"]);

        // A turn in the app: it leads from then on, and only its turn's end is the session's.
        event_in(&desktop, "app", "turn_start");
        event_in(&desktop, "terminal", "turn_complete");
        desktop.act("s", DesktopAction::Interrupt).unwrap();
        assert!(kinds(&poll_in(&desktop, "terminal", 2_000, false, 0).await).is_empty());
        assert!(desktop.presence("s").unwrap().busy, "the terminal's state isn't the session's now");
        let told = |instance: &str| {
            serde_json::from_str::<SettingsBody>(&format!(r#"{{"session":"s","instance":"{instance}","mode":"plan"}}"#))
                .unwrap()
        };
        assert!(!desktop.settings(told("terminal")));
        assert!(desktop.settings(told("app")));
        assert_eq!(kinds(&poll_in(&desktop, "app", 1_000, true, 0).await), ["interrupt"]);

        // Closed in the app, it goes on in the terminal, whose poll comes back at once to say how
        // the session stands there.
        let held = tokio::spawn({
            let desktop = desktop.clone();
            async move { poll_in(&desktop, "terminal", 2_000, false, 30_000).await }
        });
        tokio::time::sleep(Duration::from_millis(50)).await;
        event_in(&desktop, "app", "end");
        let answer = tokio::time::timeout(Duration::from_secs(5), held).await.expect("the poll came back").unwrap();
        assert!(kinds(&answer).is_empty());
        desktop.act("s", DesktopAction::Message { text: "go on".into(), id: None }).unwrap();
        assert_eq!(kinds(&poll_in(&desktop, "terminal", 2_000, false, 0).await), ["message"]);
        assert!(desktop.presence("s").unwrap().busy, "its turn is taken as started");
    }

    #[tokio::test]
    async fn a_mod_that_doesnt_say_its_process_leads_only_alone() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", false).await;
        poll_in(&desktop, "new", 1, false, 0).await;
        desktop.act("s", DesktopAction::Message { text: "hi".into(), id: None }).unwrap();
        assert!(kinds(&poll(&desktop, "s", false).await).is_empty());
        assert_eq!(kinds(&poll_in(&desktop, "new", 1, false, 0).await), ["message"]);
    }

    #[tokio::test]
    async fn messages_wait_for_the_turn_and_can_be_taken_back_meanwhile() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let message = |text: &str, id: &str| DesktopAction::Message { text: text.into(), id: Some(id.into()) };
        desktop.act("s", message("first", "a")).unwrap();
        desktop.act("s", message("second", "b")).unwrap();
        desktop.act("s", message("third", "c")).unwrap();
        desktop.act("s", DesktopAction::Interrupt).unwrap();
        // Claude works: Stop goes, the messages wait.
        let answer = poll(&desktop, "s", true).await;
        assert_eq!(answer["commands"].as_array().unwrap().len(), 1);
        assert_eq!(answer["commands"][0]["kind"], "interrupt");
        assert!(desktop.withdraw("s", "b"));
        assert!(desktop.edit("s", "c", "third, better"));
        assert!(!desktop.withdraw("s", "b"), "already gone");
        // The turn ended: the first goes, a turn of its own; the next waits for it.
        let answer = poll(&desktop, "s", false).await;
        assert_eq!(answer["commands"].as_array().unwrap().len(), 1);
        assert_eq!(answer["commands"][0]["id"], "a");
        assert!(!desktop.withdraw("s", "a"), "the mod has it");
        assert!(desktop.presence("s").unwrap().busy, "its turn is taken as started");
        poll(&desktop, "s", true).await;
        let answer = poll(&desktop, "s", false).await;
        assert_eq!(answer["commands"][0]["text"], "third, better");
        assert!(!desktop.edit("s", "c", "too late"));
    }

    #[tokio::test]
    async fn a_mod_that_says_so_or_measures_compacts() {
        let desktop = Arc::new(Desktop::default());
        // The first mod held its polls too, and knew no compacting: how long it waits says nothing.
        let first = PollBody {
            session: "old".into(),
            cwd: None,
            surface: None,
            busy: false,
            watched: None,
            wait_ms: Some(0),
            compacts: false,
            pins: false,
            steers: false,
            waiting_for: None,
            instance: None,
            active_at: None,
        };
        desktop.poll(first).await;
        assert!(!desktop.presence("old").unwrap().compacts);
        // One that measures the context came with compacting.
        desktop.measure(serde_json::from_str(r#"{"session":"old","window":200000}"#).unwrap());
        assert!(desktop.presence("old").unwrap().compacts);
        // Today's says so from its first poll: known after the daemon restarts.
        let today = PollBody {
            session: "new".into(),
            cwd: None,
            surface: None,
            busy: false,
            watched: None,
            wait_ms: Some(0),
            compacts: true,
            pins: false,
            steers: false,
            waiting_for: None,
            instance: None,
            active_at: None,
        };
        desktop.poll(today).await;
        assert!(desktop.presence("new").unwrap().compacts);
    }

    #[tokio::test]
    async fn settings_the_mod_reads_reach_phones_and_mode_and_model_go_even_mid_turn() {
        let desktop = Arc::new(Desktop::default());
        let mut events = desktop.events();
        let told = r#"{"session":"s","mode":"auto","model":"claude-opus-5-5","effort":"xhigh","sets_mode":true}"#;
        // Told before the first poll: not kept, and the mod hears so.
        assert!(!desktop.settings(serde_json::from_str(told).unwrap()));
        poll(&desktop, "s", true).await;
        // A mod of before tells nothing, and would take either for a stop.
        let mode = || DesktopAction::SetMode { mode: "plan".into() };
        let over = || DesktopAction::Override {
            model: Some("sonnet".into()),
            effort: Some("low".into()),
            title: Some("Sonnet · низкое".into()),
        };
        assert!(desktop.act("s", mode()).is_err());
        assert!(desktop.act("s", over()).is_err());
        assert!(desktop.settings(serde_json::from_str(told).unwrap()));
        let settings = desktop.presence("s").unwrap().settings.unwrap();
        assert_eq!(
            (settings.mode.as_deref(), settings.effort.as_deref(), settings.sets_mode),
            (Some("auto"), Some("xhigh"), true)
        );
        // Told again unchanged: nobody is bothered.
        desktop.settings(serde_json::from_str(told).unwrap());
        let mut states = 0;
        while let Ok(event) = events.try_recv() {
            states +=
                usize::from(matches!(&*event, DesktopEvent::State { presence: Some(p), .. } if p.settings.is_some()));
        }
        assert_eq!(states, 1);
        // A poll keeps them.
        poll(&desktop, "s", true).await;
        assert!(desktop.presence("s").unwrap().settings.is_some());

        // Claude works, and they go anyway: they apply to what comes next.
        desktop.act("s", mode()).unwrap();
        desktop.act("s", over()).unwrap();
        let answer = poll(&desktop, "s", true).await;
        assert_eq!(answer["commands"][0]["kind"], "mode");
        assert_eq!(answer["commands"][0]["mode"], "plan");
        assert_eq!(answer["commands"][1]["kind"], "override");
        assert_eq!(answer["commands"][1]["model"], "sonnet");

        desktop.event(EventBody {
            session: "s".into(),
            kind: "refused".into(),
            id: None,
            error: Some("not allowed".into()),
            waiting_for: None,
            instance: None,
        });
        assert!(matches!(&*events.try_recv().unwrap(), DesktopEvent::Refused { error, .. } if error == "not allowed"));
    }

    #[tokio::test]
    async fn compacting_waits_for_the_turn_to_end() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        assert!(desktop.act("s", DesktopAction::Compact).is_err(), "Claude is working");
        poll(&desktop, "s", false).await;
        desktop.act("s", DesktopAction::Compact).unwrap();
        assert_eq!(poll(&desktop, "s", false).await["commands"][0]["kind"], "compact");
    }

    #[tokio::test]
    async fn context_is_kept_and_told_when_it_moves() {
        let desktop = Arc::new(Desktop::default());
        let mut events = desktop.events();
        let measured: ContextBody = serde_json::from_str(
            r#"{"session":"s","tokens":124000,"window":200000,"parts":{"system":3000,"tools":15000,"messages":106000}}"#,
        )
        .unwrap();
        desktop.measure(measured);
        assert_eq!(desktop.context("s").unwrap().tokens, Some(124_000));
        assert!(
            matches!(&*events.try_recv().unwrap(), DesktopEvent::Context { context, .. } if context.window == 200_000)
        );
        desktop.measure(serde_json::from_str(r#"{"session":"s","tokens":124000,"window":200000,"parts":{"system":3000,"tools":15000,"messages":106000}}"#).unwrap());
        assert!(events.try_recv().is_err(), "the same figures again are no news");
        // Compacted: no answer since, so no fill.
        desktop.measure(serde_json::from_str(r#"{"session":"s","window":200000}"#).unwrap());
        assert_eq!(desktop.context("s").unwrap().tokens, None);
    }

    #[tokio::test(start_paused = true)]
    async fn a_held_poll_returns_when_there_is_something() {
        let desktop = Arc::new(Desktop::default());
        let held = |watched| {
            let desktop = desktop.clone();
            tokio::spawn(async move {
                desktop
                    .poll(PollBody {
                        session: "s".into(),
                        cwd: None,
                        surface: None,
                        busy: false,
                        watched: Some(watched),
                        wait_ms: Some(25_000),
                        compacts: false,
                        pins: false,
                        steers: false,
                        waiting_for: None,
                        instance: None,
                        active_at: None,
                    })
                    .await
            })
        };
        // Nothing to say: held until its time is up, and open meanwhile.
        let started = tokio::time::Instant::now();
        let quiet = held(false);
        tokio::task::yield_now().await;
        assert!(desktop.presence("s").is_some());
        assert!(quiet.await.unwrap()["commands"].as_array().unwrap().is_empty());
        assert!(started.elapsed() >= Duration::from_secs(25));

        // A message comes: answered at once.
        let waiting = held(false);
        tokio::task::yield_now().await;
        desktop.act("s", DesktopAction::Message { text: "hi".into(), id: None }).unwrap();
        let answer = waiting.await.unwrap();
        assert_eq!(answer["commands"][0]["text"], "hi");

        // A phone opens the session: answered at once, watched.
        let waiting = held(false);
        tokio::task::yield_now().await;
        let _watch = desktop.watch("s");
        assert_eq!(waiting.await.unwrap()["watched"], true);
    }

    #[tokio::test]
    async fn presence_follows_polls_and_turns() {
        let desktop = Arc::new(Desktop::default());
        assert!(desktop.presence("s").is_none());
        poll(&desktop, "s", false).await;
        assert_eq!(
            desktop.presence("s"),
            Some(DesktopPresence {
                hook_control: None,
                surface: Some("desktop".into()),
                busy: false,
                compacts: false,
                settings: None,
                compacting_since: None,
                steers: false,
                waiting_for: None,
            })
        );
        desktop.event(EventBody {
            session: "s".into(),
            kind: "turn_start".into(),
            id: None,
            error: None,
            waiting_for: None,
            instance: None,
        });
        assert!(desktop.presence("s").unwrap().busy);
        desktop.event(EventBody {
            session: "s".into(),
            kind: "end".into(),
            id: None,
            error: None,
            waiting_for: None,
            instance: None,
        });
        assert!(desktop.presence("s").is_none());
    }

    #[tokio::test]
    async fn a_compaction_shows_from_its_start_to_its_end() {
        let desktop = Arc::new(Desktop::default());
        let event = |kind: &str| EventBody {
            session: "s".into(),
            kind: kind.into(),
            id: None,
            error: None,
            waiting_for: None,
            instance: None,
        };
        poll(&desktop, "s", true).await;
        let mut events = desktop.events();
        desktop.event(event("compact_start"));
        let since = desktop.presence("s").unwrap().compacting_since.expect("compacting");
        assert!(
            matches!(&*events.try_recv().unwrap(), DesktopEvent::State { presence: Some(p), .. } if p.compacting_since == Some(since))
        );
        // A poll in the middle tells only what the mod knows of its turn: the compaction stays.
        poll(&desktop, "s", true).await;
        assert_eq!(desktop.presence("s").unwrap().compacting_since, Some(since));
        desktop.event(event("compact_end"));
        assert_eq!(desktop.presence("s").unwrap().compacting_since, None);

        // Its end lost, the turn's end ends it.
        desktop.event(event("compact_start"));
        desktop.event(event("turn_complete"));
        assert_eq!(desktop.presence("s").unwrap().compacting_since, None);
    }

    #[tokio::test]
    async fn questions_beside_the_macs_dialog_wait_for_a_phone_until_the_dialog_is_answered() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let mut events = desktop.events();
        let body = |id: &str| PermissionBody {
            session: "s".into(),
            tool_name: "AskUserQuestion".into(),
            input: json!({"questions": []}),
            tool_use_id: Some(id.into()),
            wait_ms: Some(60 * 60 * 1000),
            beside: true,
            hold_ms: None,
            resume: None,
        };
        let ask = |id: &'static str| {
            let desktop = desktop.clone();
            tokio::spawn(async move { permission(&desktop, body(id)).await })
        };

        // No phone has the session open: held all the same, for one that comes, calling nobody.
        let waiting = ask("q1");
        let request_id = loop {
            if let DesktopEvent::Permission { ask, calls, .. } = &*events.recv().await.unwrap() {
                assert!(!calls, "the Mac's person has it");
                break ask.request_id.clone();
            }
        };
        // A phone that turns away and the route set to the Mac leave it waiting: the Mac's dialog
        // is up already.
        desktop.watch("s").stop();
        desktop.set_route(DecisionRoute::Mac);
        assert_eq!(desktop.pending("s").len(), 1);
        desktop
            .act(
                "s",
                DesktopAction::Decide {
                    request_id,
                    decision: DesktopDecision::Allow,
                    message: None,
                    updated_input: Some(json!({"answers": {"Q": "A"}})),
                    updated_permissions: None,
                },
            )
            .unwrap();
        let answer = waiting.await.unwrap();
        assert_eq!(answer["decision"], "allow");
        assert_eq!(answer["updated_input"]["answers"]["Q"], "A");

        // Answered in the Mac's dialog first: the mod says so, and the phones' card goes.
        let waiting = ask("q2");
        while desktop.pending("s").is_empty() {
            tokio::task::yield_now().await;
        }
        let settled = |kind: &str, id: Option<&str>| EventBody {
            session: "s".into(),
            kind: kind.into(),
            id: id.map(str::to_string),
            error: None,
            waiting_for: None,
            instance: None,
        };
        desktop.event(settled("settled", Some("another")));
        assert_eq!(desktop.pending("s").len(), 1);
        desktop.event(settled("settled", Some("q2")));
        assert_eq!(waiting.await.unwrap()["decision"], "ask");
        assert!(desktop.pending("s").is_empty());

        // The turn's end takes back whatever still waits.
        let waiting = ask("q3");
        while desktop.pending("s").is_empty() {
            tokio::task::yield_now().await;
        }
        desktop.event(settled("turn_complete", None));
        assert_eq!(waiting.await.unwrap()["decision"], "ask");
        assert!(desktop.pending("s").is_empty());
    }

    /// Claude Code ends a mod's request after half a minute: a permission a phone takes longer to
    /// answer waits a request at a time, and the phone's card stays meanwhile.
    #[tokio::test]
    async fn a_permission_waits_for_the_phone_a_request_at_a_time() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let _watch = desktop.watch("s");
        let mut events = desktop.events();
        let asked = PermissionBody {
            session: "s".into(),
            tool_name: "Bash".into(),
            input: json!({"command": "ls"}),
            tool_use_id: None,
            wait_ms: Some(60 * 60 * 1000),
            beside: false,
            hold_ms: Some(20),
            resume: None,
        };
        let again = |id: &str| PermissionBody {
            session: "s".into(),
            tool_name: String::new(),
            input: Value::Null,
            tool_use_id: None,
            wait_ms: None,
            beside: false,
            hold_ms: Some(20),
            resume: Some(id.into()),
        };

        let first = permission(&desktop, asked).await;
        let request_id = first["pending"].as_str().expect("still waiting for the phone").to_string();
        assert_eq!(desktop.pending("s").len(), 1, "the phone's card stays between requests");
        assert!(matches!(&*events.recv().await.unwrap(), DesktopEvent::Permission { .. }));
        assert_eq!(permission(&desktop, again(&request_id)).await["pending"], request_id.as_str());
        // Not another session's to ask for.
        let mut elsewhere = again(&request_id);
        elsewhere.session = "other".into();
        assert_eq!(permission(&desktop, elsewhere).await["decision"], "ask");

        // The phone answers between two requests: the next one has it at once.
        desktop
            .act(
                "s",
                DesktopAction::Decide {
                    request_id: request_id.clone(),
                    decision: DesktopDecision::Allow,
                    message: None,
                    updated_input: None,
                    updated_permissions: None,
                },
            )
            .unwrap();
        assert_eq!(permission(&desktop, again(&request_id)).await["decision"], "allow");
        assert!(desktop.state.lock().unwrap().parked.is_empty());
    }

    /// A mod that stops asking for a permission (Stop at the Mac, the mod reloaded) leaves no card
    /// on the phones.
    #[tokio::test]
    async fn a_permission_nobody_asks_for_again_goes() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let _watch = desktop.watch("s");
        let asked = PermissionBody {
            session: "s".into(),
            tool_name: "Bash".into(),
            input: json!({"command": "ls"}),
            tool_use_id: None,
            wait_ms: None,
            beside: false,
            hold_ms: Some(20),
            resume: None,
        };
        let request_id = permission(&desktop, asked).await["pending"].as_str().unwrap().to_string();
        let mut events = desktop.events();
        desktop.sweep();
        assert_eq!(desktop.pending("s").len(), 1, "its mod may still ask again");
        desktop.state.lock().unwrap().parked.get_mut(&request_id).unwrap().due = Instant::now();
        tokio::time::sleep(Duration::from_millis(5)).await;
        desktop.sweep();
        assert!(desktop.pending("s").is_empty());
        assert!(
            matches!(&*events.recv().await.unwrap(), DesktopEvent::Resolved { request_id: gone, .. } if *gone == request_id)
        );
    }

    /// A phone sends a waiting message into the turn under way: the mod gets it at once, marked
    /// `now`, while the next one goes on waiting for the turn.
    #[tokio::test]
    async fn a_message_sent_now_goes_into_the_turn() {
        let desktop = Arc::new(Desktop::default());
        let steering = |busy: bool, steers: bool| PollBody {
            session: "s".into(),
            cwd: None,
            surface: Some("desktop".into()),
            busy,
            watched: None,
            wait_ms: None,
            compacts: true,
            pins: false,
            steers,
            waiting_for: None,
            instance: None,
            active_at: None,
        };
        desktop.poll(steering(true, false)).await;
        desktop.act("s", DesktopAction::Message { text: "first".into(), id: Some("m1".into()) }).unwrap();
        desktop.act("s", DesktopAction::Message { text: "second".into(), id: Some("m2".into()) }).unwrap();
        assert!(desktop.send_now("s", "m1").is_err(), "a mod of before would hold it for the turn");
        assert_eq!(desktop.poll(steering(true, true)).await["commands"].as_array().unwrap().len(), 0);

        assert!(desktop.send_now("s", "m1").unwrap());
        let commands = desktop.poll(steering(true, true)).await["commands"].clone();
        assert_eq!(commands.as_array().unwrap().len(), 1);
        assert_eq!(commands[0]["id"], "m1");
        assert_eq!(commands[0]["now"], true);
        assert!(!desktop.send_now("s", "m1").unwrap(), "the mod has it");
        assert!(!desktop.withdraw("s", "m1"));

        // The other one waits for the turn to end, as before, and goes without `now`.
        let commands = desktop.poll(steering(false, true)).await["commands"].clone();
        assert_eq!(commands[0]["id"], "m2");
        assert!(commands[0].get("now").is_none());
    }

    /// A client that opens the session sees the phones' messages held for it, one sent into the
    /// turn too until the turn ends, by which Claude has read it; an agent's host keeps its own.
    #[tokio::test]
    async fn held_messages_are_told_until_claude_has_them() {
        let desktop = Arc::new(Desktop::default());
        let steering = |busy: bool| PollBody {
            session: "s".into(),
            cwd: None,
            surface: Some("desktop".into()),
            busy,
            watched: None,
            wait_ms: None,
            compacts: true,
            pins: false,
            steers: true,
            waiting_for: None,
            instance: None,
            active_at: None,
        };
        let held = |desktop: &Desktop| {
            desktop
                .messages("s")
                .map(|m| m.iter().map(|m| format!("{}:{}:{}", m.id, m.text, m.now)).collect::<Vec<_>>())
        };
        assert_eq!(held(&desktop), None, "not open");
        desktop.poll(steering(true)).await;
        assert_eq!(held(&desktop), Some(Vec::new()));

        let mut events = desktop.events();
        desktop.act("s", DesktopAction::Message { text: "first".into(), id: Some("m1".into()) }).unwrap();
        assert!(matches!(&*events.try_recv().unwrap(), DesktopEvent::State { .. }), "told as it comes");
        desktop.act("s", DesktopAction::Message { text: "second".into(), id: Some("m2".into()) }).unwrap();
        assert!(desktop.edit("s", "m2", "second, better"));
        assert_eq!(held(&desktop).unwrap(), ["m1:first:false", "m2:second, better:false"]);

        // Taken into the turn, it is still Claude's to read after the tool calls running.
        assert!(desktop.send_now("s", "m1").unwrap());
        desktop.poll(steering(true)).await;
        assert_eq!(held(&desktop).unwrap(), ["m1:first:true", "m2:second, better:false"]);
        assert!(!desktop.withdraw("s", "m1"), "the mod has it");

        // The turn ended: Claude has the first, and the mod the second, a turn of its own.
        let commands = desktop.poll(steering(false)).await["commands"].clone();
        assert_eq!(commands[0]["id"], "m2");
        assert_eq!(held(&desktop), Some(Vec::new()));

        let hosted = DesktopPresence {
            hook_control: None,
            surface: None,
            busy: true,
            compacts: false,
            settings: None,
            compacting_since: None,
            steers: true,
            waiting_for: None,
        };
        desktop.host_state("h", Some(hosted), None, None);
        assert_eq!(desktop.messages("h"), None, "its host keeps its queue");
    }

    /// What the session waits on at the Mac reaches the phones following it, and goes once it
    /// waits no more.
    #[tokio::test]
    async fn waiting_at_the_mac_is_told() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let mut events = desktop.events();
        let state = |waiting_for: Option<&str>| EventBody {
            session: "s".into(),
            kind: "state".into(),
            id: None,
            error: None,
            waiting_for: waiting_for.map(str::to_string),
            instance: None,
        };
        desktop.event(state(Some("permission prompt")));
        assert_eq!(desktop.presence("s").unwrap().waiting_for.as_deref(), Some("permission prompt"));
        let DesktopEvent::State { presence: Some(presence), .. } = &*events.recv().await.unwrap() else {
            panic!("not told")
        };
        assert_eq!(presence.waiting_for.as_deref(), Some("permission prompt"));
        desktop.event(state(None));
        assert!(desktop.presence("s").unwrap().waiting_for.is_none());
    }

    #[tokio::test]
    async fn permission_goes_to_the_mac_unless_a_phone_watches() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let body = || PermissionBody {
            session: "s".into(),
            tool_name: "Bash".into(),
            input: json!({"command": "ls"}),
            tool_use_id: None,
            wait_ms: None,
            beside: false,
            hold_ms: None,
            resume: None,
        };
        assert_eq!(permission(&desktop, body()).await["decision"], "ask");

        let watch = desktop.watch("s");
        let mut events = desktop.events();
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move { permission(&desktop, body()).await }
        });
        let request_id = loop {
            if let DesktopEvent::Permission { ask, .. } = &*events.recv().await.unwrap() {
                break ask.request_id.clone();
            }
        };
        assert_eq!(desktop.pending("s").len(), 1);
        desktop
            .act(
                "s",
                DesktopAction::Decide {
                    request_id: request_id.clone(),
                    decision: DesktopDecision::Deny,
                    message: Some("no".into()),
                    updated_input: None,
                    updated_permissions: None,
                },
            )
            .unwrap();
        let answer = waiting.await.unwrap();
        assert_eq!(answer["decision"], "deny");
        assert_eq!(answer["message"], "no");
        assert!(answer.get("updated_input").is_none());
        assert!(desktop.pending("s").is_empty());

        // An allow carries the phone's answers and the mode to go on in.
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move { permission(&desktop, body()).await }
        });
        let request_id = loop {
            if let DesktopEvent::Permission { ask, .. } = &*events.recv().await.unwrap() {
                break ask.request_id.clone();
            }
        };
        desktop
            .act(
                "s",
                DesktopAction::Decide {
                    request_id,
                    decision: DesktopDecision::Allow,
                    message: None,
                    updated_input: Some(json!({"answers": {"Q": "A"}})),
                    updated_permissions: Some(
                        json!([{"type": "setMode", "mode": "acceptEdits", "destination": "session"}]),
                    ),
                },
            )
            .unwrap();
        let answer = waiting.await.unwrap();
        assert_eq!(answer["decision"], "allow");
        assert_eq!(answer["updated_input"]["answers"]["Q"], "A");
        assert_eq!(answer["updated_permissions"][0]["mode"], "acceptEdits");

        // A client's reply goes to the mod in Claude Code's terms: one Claude doesn't take for the
        // call is refused, and the call goes on waiting; leaving it to the Mac raises its dialog.
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move { permission(&desktop, body()).await }
        });
        let request_id = loop {
            if let DesktopEvent::Permission { ask, .. } = &*events.recv().await.unwrap() {
                break ask.request_id.clone();
            }
        };
        assert!(desktop.reply("s", &request_id, Reply::Answers { answers: vec![] }).is_err());
        assert!(desktop.holds("s", &request_id) && !desktop.holds("t", &request_id));
        desktop.reply("s", &request_id, Reply::Pass).unwrap();
        assert_eq!(waiting.await.unwrap()["decision"], "ask");
        assert!(!desktop.holds("s", &request_id));

        // The last phone turning away hands a waiting permission back to the Mac at once.
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move { permission(&desktop, body()).await }
        });
        while desktop.pending("s").is_empty() {
            tokio::task::yield_now().await;
        }
        watch.stop();
        let answer = tokio::time::timeout(Duration::from_secs(2), waiting).await.expect("handed back at once").unwrap();
        assert_eq!(answer["decision"], "ask");
    }

    #[tokio::test]
    async fn a_phone_that_lost_the_session_finds_its_decision_on_coming_back() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let watch = desktop.watch("s");
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move {
                let body = PermissionBody {
                    session: "s".into(),
                    tool_name: "AskUserQuestion".into(),
                    input: json!({"questions": []}),
                    tool_use_id: None,
                    wait_ms: None,
                    beside: false,
                    hold_ms: None,
                    resume: None,
                };
                permission(&desktop, body).await
            }
        });
        while desktop.pending("s").is_empty() {
            tokio::task::yield_now().await;
        }

        // The app went to the background and its connection with it: the phone comes back.
        drop(watch);
        desktop.sweep();
        assert_eq!(poll(&desktop, "s", true).await["watched"], true, "the mod still asks the phone");
        let back = desktop.watch("s");
        assert_eq!(desktop.pending("s").len(), 1, "still there for the phone");

        // Gone longer than it may be: the Mac asks.
        drop(back);
        desktop.state.lock().unwrap().left.insert("s".into(), Instant::now().checked_sub(LINGER).unwrap());
        desktop.sweep();
        assert_eq!(waiting.await.unwrap()["decision"], "ask");
        assert_eq!(poll(&desktop, "s", true).await["watched"], false);
    }

    #[tokio::test]
    async fn the_route_picks_who_answers() {
        let desktop = Arc::new(Desktop::new(DecisionRoute::Mac));
        poll(&desktop, "s", true).await;
        let body = || PermissionBody {
            session: "s".into(),
            tool_name: "Bash".into(),
            input: json!({"command": "ls"}),
            tool_use_id: None,
            wait_ms: None,
            beside: false,
            hold_ms: None,
            resume: None,
        };
        let watch = desktop.watch("s");
        // The Mac's: not even a phone with the session open is asked.
        assert_eq!(permission(&desktop, body()).await["decision"], "ask");
        watch.stop();

        // Phones first: with none watching, held once a phone takes pushes, and the mod hears so.
        desktop.set_route(DecisionRoute::Phone);
        assert_eq!(permission(&desktop, body()).await["decision"], "ask", "no phone to hear of it");
        desktop.set_pushes(true);
        assert_eq!(poll(&desktop, "s", true).await["watched"], true);
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move { permission(&desktop, body()).await }
        });
        while desktop.pending("s").is_empty() {
            tokio::task::yield_now().await;
        }

        // Back to the Mac: what waits goes to its dialog.
        desktop.set_route(DecisionRoute::Mac);
        assert_eq!(waiting.await.unwrap()["decision"], "ask");
    }

    #[tokio::test]
    async fn a_decision_for_another_session_leaves_it_waiting() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let _watch = desktop.watch("s");
        let mut events = desktop.events();
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move {
                let body = PermissionBody {
                    session: "s".into(),
                    tool_name: "Bash".into(),
                    input: json!({"command": "ls"}),
                    tool_use_id: None,
                    wait_ms: None,
                    beside: false,
                    hold_ms: None,
                    resume: None,
                };
                permission(&desktop, body).await
            }
        });
        let request_id = loop {
            if let DesktopEvent::Permission { ask, .. } = &*events.recv().await.unwrap() {
                break ask.request_id.clone();
            }
        };
        let decide = |session: &str| {
            desktop.act(
                session,
                DesktopAction::Decide {
                    request_id: request_id.clone(),
                    decision: DesktopDecision::Allow,
                    message: None,
                    updated_input: None,
                    updated_permissions: None,
                },
            )
        };
        assert!(decide("other").is_err());
        assert_eq!(desktop.pending("s").len(), 1, "still waits for its own session's answer");
        let listed: Vec<_> = desktop.waiting().into_iter().map(|(session, ask)| (session, ask.request_id)).collect();
        assert_eq!(listed, [("s".to_string(), request_id.clone())], "listed with its own session");
        assert!(!waiting.is_finished());
        decide("s").unwrap();
        assert_eq!(waiting.await.unwrap()["decision"], "allow");
        assert!(desktop.waiting().is_empty());
    }

    #[tokio::test]
    async fn left_alone_the_mac_hands_decisions_to_phones_until_it_is_used() {
        let desktop = Arc::new(Desktop::default());
        poll(&desktop, "s", true).await;
        let body = PermissionBody {
            session: "s".into(),
            tool_name: "Bash".into(),
            input: json!({"command": "ls"}),
            tool_use_id: None,
            wait_ms: Some(65 * 60 * 1000),
            beside: false,
            hold_ms: None,
            resume: None,
        };

        // The mod hears it at once: a poll that last heard "not watched" comes back.
        let held = tokio::spawn({
            let desktop = desktop.clone();
            async move {
                desktop
                    .poll(PollBody {
                        session: "s".into(),
                        cwd: None,
                        surface: Some("desktop".into()),
                        busy: true,
                        watched: Some(false),
                        wait_ms: Some(20_000),
                        compacts: false,
                        pins: false,
                        steers: false,
                        waiting_for: None,
                        instance: None,
                        active_at: None,
                    })
                    .await
            }
        });
        tokio::task::yield_now().await;
        desktop.set_away(true);
        let answer = tokio::time::timeout(Duration::from_secs(2), held).await.expect("the poll returned").unwrap();
        assert_eq!(answer["watched"], true);

        // Held for a phone though none has the session open; back at the Mac, its dialog asks.
        let mut events = desktop.events();
        let waiting = tokio::spawn({
            let desktop = desktop.clone();
            async move { permission(&desktop, body).await }
        });
        loop {
            if let DesktopEvent::Permission { .. } = &*events.recv().await.unwrap() {
                break;
            }
        }
        assert!(!desktop.watched("s"));
        assert_eq!(desktop.pending("s").len(), 1);
        desktop.set_away(false);
        let answer = tokio::time::timeout(Duration::from_secs(2), waiting).await.expect("released").unwrap();
        assert_eq!(answer["decision"], "ask");
        assert!(desktop.pending("s").is_empty());
    }

    /// A poll of a mod in the desktop app, which says whether it knows `pin`.
    async fn poll_pins(desktop: &Arc<Desktop>, session: &str, pins: bool) -> Value {
        desktop
            .poll(PollBody {
                session: session.into(),
                cwd: None,
                surface: Some("desktop".into()),
                busy: false,
                watched: None,
                wait_ms: None,
                compacts: true,
                pins,
                steers: false,
                waiting_for: None,
                instance: None,
                active_at: None,
            })
            .await
    }

    fn pinned(desktop: &Desktop, by: &str, id: &Value, error: Option<&str>) {
        desktop.event(EventBody {
            session: by.into(),
            kind: "pinned".into(),
            id: id.as_str().map(str::to_string),
            error: error.map(str::to_string),
            waiting_for: None,
            instance: None,
        });
    }

    #[tokio::test]
    async fn a_pin_goes_through_the_sessions_own_mod_or_another_that_knows_it() {
        let desktop = Arc::new(Desktop::default());
        poll_pins(&desktop, "old", false).await;
        let error = desktop.pin("a", "local_a", true).await.unwrap_err();
        assert!(error.to_string().contains("open any session"), "a mod of before would take it for a stop");
        assert_eq!(poll_pins(&desktop, "old", false).await["commands"].as_array().unwrap().len(), 0);

        // Open in the app itself: its own mod pins it as "self".
        poll_pins(&desktop, "a", true).await;
        poll_pins(&desktop, "b", true).await;
        let asked = tokio::spawn({
            let desktop = desktop.clone();
            async move { desktop.pin("a", "local_a", true).await }
        });
        tokio::task::yield_now().await;
        let command = poll_pins(&desktop, "a", true).await["commands"][0].clone();
        assert_eq!((command["kind"].as_str(), command["target"].as_str()), (Some("pin"), Some("self")));
        assert_eq!(command["pinned"], true);
        pinned(&desktop, "a", &command["id"], None);
        asked.await.unwrap().unwrap();

        // Closed, it is pinned by another's mod, by the app's id; the app's refusal comes back.
        let asked = tokio::spawn({
            let desktop = desktop.clone();
            async move { desktop.pin("c", "local_c", false).await }
        });
        tokio::task::yield_now().await;
        let mut commands = Vec::new();
        for by in ["a", "b"] {
            if let Some(command) = poll_pins(&desktop, by, true).await["commands"].get(0).cloned() {
                commands.push((by, command));
            }
        }
        let [(by, command)] = &commands[..] else { panic!("one mod pins: {commands:?}") };
        assert_eq!((command["target"].as_str(), command["pinned"].as_bool()), (Some("local_c"), Some(false)));
        pinned(&desktop, by, &command["id"], Some("Session \"local_c\" is archived"));
        assert!(asked.await.unwrap().unwrap_err().to_string().contains("archived"));
    }

    #[tokio::test(start_paused = true)]
    async fn a_pin_nobody_did_in_time_is_not_done_later() {
        let desktop = Arc::new(Desktop::default());
        poll_pins(&desktop, "a", true).await;
        let error = desktop.pin("c", "local_c", true).await.unwrap_err();
        assert!(error.to_string().contains("didn't answer"));
        assert_eq!(poll_pins(&desktop, "a", true).await["commands"].as_array().unwrap().len(), 0);
    }
}
