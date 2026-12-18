//! Agents whose sessions live in a host process of their own (DeepSeek Harness), served to the
//! daemon by a plugin running there, over `agents.sock` (`aeon_proto::host`). The plugin is the
//! agent's adapter and reads the agent's formats; here the daemon keeps what each host said, lists
//! its sessions beside Claude's, follows them for clients, and passes clients' requests and
//! replies on.
//!
//! To a client a host's session is one open on the Mac: its state is a `DesktopPresence`, its
//! decisions wait in `Desktop` and go where the person picked (`DecisionRoute`), and it is driven
//! with `DesktopAction`s. What a host said of itself and its sessions is kept in `hosts/<agent>.json`
//! in the daemon's home, so the list shows them while the host is down; a client that asks for one
//! of them then has the daemon start the host, when the host said how.

use std::collections::HashMap;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use aeon_proto::agent::AgentInfo;
use aeon_proto::decision::Reply;
use aeon_proto::host::{
    Created, DaemonFrame, Followed, Found, HostDecision, HostFrame, HostRequest, HostSession, Image, Launch, Page,
    QueueAction, SessionState, VERSION,
};
use aeon_proto::timeline::Record;
use aeon_proto::{DesktopAction, DesktopPresence, FrameReader, ModelOption, SessionInfo, SlashCommand, write_frame};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{mpsc, oneshot, watch};

use crate::desktop::{AWAY_WAIT, ContextUsage, Desktop, DesktopEvent, PERMISSION_WAIT, PermissionAsk};
use crate::git::Branches;
use crate::store::now_ms;

/// How long a host has to say who it is once connected.
const HELLO_WAIT: Duration = Duration::from_secs(10);
/// How long a client waits for a host the daemon started.
const LAUNCH_WAIT: Duration = Duration::from_secs(30);
/// How long a request waits for the host's answer.
const ANSWER_WAIT: Duration = Duration::from_secs(30);
/// A search is a person waiting with the list empty: a host slower than this is left out.
const SEARCH_WAIT: Duration = Duration::from_secs(5);
/// A compaction takes a model's request, a minute or two.
const COMPACT_WAIT: Duration = Duration::from_secs(15 * 60);
/// How often what the hosts said is written to the daemon's home, when it changed.
const SAVE_EVERY: Duration = Duration::from_secs(5);

pub struct Hosted {
    /// Where what each host said is kept: `<home>/hosts`.
    dir: PathBuf,
    pub(super) desktop: Arc<Desktop>,
    policy: Arc<crate::agents::Policy>,
    state: Mutex<State>,
    /// A host's sessions changed: lists phones watch look again.
    changed: watch::Sender<u64>,
    /// A host connected: those waiting for one look again.
    joined: watch::Sender<u64>,
    next_id: AtomicU64,
    /// The branch of each session's folder: a host doesn't say it.
    branches: Branches,
}

#[derive(Default)]
struct State {
    agents: HashMap<String, Agent>,
}

struct Agent {
    known: Known,
    link: Option<Link>,
    /// `known` changed since it was last written.
    dirty: bool,
}

/// What a host said that outlives its connection.
#[derive(Serialize, Deserialize, Clone)]
struct Known {
    agent: AgentInfo,
    version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    launch: Option<Launch>,
    #[serde(default)]
    sessions: HashMap<String, HostSession>,
    #[serde(default)]
    models: Vec<ModelOption>,
    /// The slash commands sessions in each folder can run.
    #[serde(default)]
    commands: HashMap<String, Vec<SlashCommand>>,
}

impl Known {
    /// The app the daemon opens to start the host: a Mac app, on a Mac.
    fn app(&self) -> Option<&str> {
        match &self.launch {
            Some(Launch::MacApp { bundle_id }) if cfg!(target_os = "macos") => Some(bundle_id),
            _ => None,
        }
    }
}

/// A host's connection.
struct Link {
    id: u64,
    /// Only an in-process adapter can attest which local server it actually reached.
    shared_socket: Option<PathBuf>,
    out: mpsc::UnboundedSender<DaemonFrame>,
    /// Requests waiting for their reply, by id.
    replies: HashMap<u64, oneshot::Sender<Result<Option<Value>, String>>>,
    /// Follows, by id: where their records go.
    follows: HashMap<u64, mpsc::UnboundedSender<FollowEvent>>,
}

/// What a follow hears.
#[derive(Debug)]
pub enum FollowEvent {
    Records(Vec<Record>),
    /// The follow ended: the host went, or can't go on (why).
    Ended(Option<String>),
}

/// A session followed through its host, from where its reply said, until dropped.
pub struct Follow {
    pub followed: Followed,
    /// The backlog, then each new record, as the host sends them.
    pub events: mpsc::UnboundedReceiver<FollowEvent>,
    _unfollow: Unfollow,
}

struct Unfollow {
    hosted: Arc<Hosted>,
    agent: String,
    link: u64,
    follow: u64,
}

impl Drop for Unfollow {
    fn drop(&mut self) {
        let mut state = self.hosted.state.lock().unwrap();
        if let Some(link) =
            state.agents.get_mut(&self.agent).and_then(|a| a.link.as_mut()).filter(|l| l.id == self.link)
            && link.follows.remove(&self.follow).is_some()
        {
            let _ = link.out.send(DaemonFrame::Unfollow { follow: self.follow });
        }
    }
}

impl Hosted {
    /// The hosts' agents as they were last heard of, from `<home>/hosts`.
    pub fn load(home: &Path, desktop: Arc<Desktop>, policy: Arc<crate::agents::Policy>) -> Self {
        let dir = home.join("hosts");
        let mut agents = HashMap::new();
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.extension().is_none_or(|e| e != "json") {
                continue;
            }
            match std::fs::read(&path)
                .map_err(anyhow::Error::from)
                .and_then(|b| Ok(serde_json::from_slice::<Known>(&b)?))
            {
                Ok(known) => {
                    agents.insert(known.agent.id.clone(), Agent { known, link: None, dirty: false });
                }
                Err(e) => tracing::warn!(path = %path.display(), "agent host's sessions not read: {e:#}"),
            }
        }
        Self {
            dir,
            desktop,
            policy,
            state: Mutex::new(State { agents }),
            changed: watch::channel(0).0,
            joined: watch::channel(0).0,
            next_id: AtomicU64::new(1),
            branches: Branches::default(),
        }
    }

    fn next(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    // MARK: What clients read

    /// Changes to the hosts' sessions from now on.
    pub fn changes(&self) -> watch::Receiver<u64> {
        self.changed.subscribe()
    }

    /// The agents of the hosts heard of that are enabled by the daemon's policy.
    pub fn agents(&self) -> Vec<AgentInfo> {
        let state = self.state.lock().unwrap();
        let mut agents: Vec<AgentInfo> = state
            .agents
            .values()
            .filter(|a| self.policy.enabled(&a.known.agent.id))
            .map(|a| a.known.agent.clone())
            .collect();
        agents.sort_by(|a, b| a.id.cmp(&b.id));
        agents
    }

    /// Live snapshot of enabled hosted agents for `status.json`: id, whether its plugin is
    /// connected, how many sessions it holds, and how many of those are currently busy.
    pub fn status_snapshot(&self, presences: &HashMap<String, DesktopPresence>) -> Vec<(String, bool, usize, usize)> {
        let state = self.state.lock().unwrap();
        let mut out: Vec<(String, bool, usize, usize)> = state
            .agents
            .iter()
            .filter(|(id, _)| self.policy.enabled(id))
            .map(|(id, a)| {
                let connected = a.link.is_some();
                let sessions = a.known.sessions.len();
                let busy = if connected {
                    a.known.sessions.keys().filter(|sid| presences.get(*sid).is_some_and(|p| p.busy)).count()
                } else {
                    0
                };
                (id.clone(), connected, sessions, busy)
            })
            .collect();
        out.sort_by(|a, b| a.0.cmp(&b.0));
        out
    }

    /// The agent whose host has this session, ignoring policy.
    pub fn any_agent_of(&self, session: &str) -> Option<String> {
        let state = self.state.lock().unwrap();
        state.agents.iter().find(|(_, a)| a.known.sessions.contains_key(session)).map(|(id, _)| id.clone())
    }

    /// The agent whose host has this session, when that agent is enabled.
    pub fn agent_of(&self, session: &str) -> Option<String> {
        self.any_agent_of(session).filter(|id| self.policy.enabled(id))
    }

    /// Whether the session is one of an enabled host's.
    pub fn knows(&self, session: &str) -> bool {
        self.agent_of(session).is_some()
    }

    /// Whether the session's host is connected and enabled.
    pub fn online(&self, session: &str) -> bool {
        let state = self.state.lock().unwrap();
        state
            .agents
            .iter()
            .any(|(id, a)| self.policy.enabled(id) && a.link.is_some() && a.known.sessions.contains_key(session))
    }

    /// The agent of the session when reaching it means opening the agent's app first: its host
    /// isn't connected, and said how to start it.
    pub fn starts(&self, session: &str) -> Option<String> {
        let state = self.state.lock().unwrap();
        state
            .agents
            .iter()
            .find(|(id, a)| self.policy.enabled(id) && a.known.sessions.contains_key(session))
            .filter(|(_, a)| a.link.is_none() && a.known.app().is_some())
            .map(|(id, _)| id.clone())
    }

    /// What clients call the agent.
    pub fn name(&self, agent: &str) -> String {
        let state = self.state.lock().unwrap();
        state.agents.get(agent).map_or_else(|| agent.to_string(), |a| a.known.agent.name.clone())
    }

    /// Every session of the enabled hosts, as the list has them; what they are doing comes from `Desktop`.
    pub fn sessions(&self) -> Vec<SessionInfo> {
        self.matching(|_| true)
    }

    /// A pin can change without moving the session into the phone's newest page.
    pub fn pin_changes(&self, sent: &HashMap<String, SessionInfo>) -> Vec<SessionInfo> {
        self.matching(|s| s.pinned != sent.get(&s.id).and_then(|old| old.pinned))
    }

    fn matching(&self, include: impl Fn(&HostSession) -> bool) -> Vec<SessionInfo> {
        let mut sessions: Vec<SessionInfo> = {
            let state = self.state.lock().unwrap();
            state
                .agents
                .iter()
                .filter(|(agent, _)| self.policy.enabled(agent))
                .flat_map(|(agent, a)| a.known.sessions.values().filter(|s| include(s)).map(move |s| info(agent, s)))
                .collect()
        };
        for session in &mut sessions {
            session.git_branch = session.cwd.as_deref().and_then(|cwd| self.branches.of(Path::new(cwd)));
        }
        sessions
    }

    /// The session's name, as a push titles it.
    pub fn title(&self, session: &str) -> Option<String> {
        let state = self.state.lock().unwrap();
        let s = state.agents.values().find_map(|a| a.known.sessions.get(session))?;
        let folder = s.cwd.as_deref().and_then(|c| Path::new(c).file_name()).map(|n| n.to_string_lossy().into_owned());
        s.title.clone().or_else(|| s.last_prompt.clone()).or(folder)
    }

    /// The models the agent's host last offered; none for an agent no host has or that is disabled.
    pub fn models(&self, agent: &str) -> Option<Vec<ModelOption>> {
        if !self.policy.enabled(agent) {
            return None;
        }
        Some(self.state.lock().unwrap().agents.get(agent)?.known.models.clone())
    }

    /// The slash commands the agent's sessions in `cwd` can run, or, before the host listed that
    /// folder, those of another: they differ little. None for an agent no host has or that is
    /// disabled.
    pub fn commands(&self, agent: &str, cwd: &str) -> Option<Vec<SlashCommand>> {
        if !self.policy.enabled(agent) {
            return None;
        }
        let state = self.state.lock().unwrap();
        let commands = &state.agents.get(agent)?.known.commands;
        Some(commands.get(cwd).or_else(|| commands.values().next()).cloned().unwrap_or_default())
    }

    /// Reconciles `Desktop` state and notifies `watch_sessions` subscribers after `agents.json`
    /// changes on disk.
    pub fn sync_policy(&self) {
        let updates = {
            let state = self.state.lock().unwrap();
            let mut out = Vec::new();
            for (agent, entry) in &state.agents {
                if !self.policy.enabled(agent) {
                    for id in entry.known.sessions.keys() {
                        out.push((id.clone(), None));
                    }
                } else if entry.link.is_some() {
                    for (id, s) in &entry.known.sessions {
                        out.push((id.clone(), Some(s.state.clone())));
                    }
                }
            }
            out
        };
        for (id, state) in updates {
            match state {
                None => {
                    self.desktop.host_state(&id, None, None, None);
                    self.desktop.abandon(&id);
                }
                Some(state) => {
                    self.desktop.host_state(&id, Some(presence(&state)), state.busy_since_ms, state.external_queue);
                }
            }
        }
        self.changed.send_modify(|n| *n = n.wrapping_add(1));
    }

    // MARK: What clients do

    /// Follows the session through its host, from `from_line`, or from a window of its latest
    /// records the host picks (about `tail` lines).
    pub async fn follow(self: &Arc<Self>, session: &str, from_line: Option<u64>, tail: Option<u64>) -> Result<Follow> {
        let agent = self.agent_of(session).context("no such session")?;
        self.reach(&agent).await?;
        let follow = self.next();
        let (tx, events) = mpsc::unbounded_channel();
        let link = {
            let mut state = self.state.lock().unwrap();
            let link = live(&mut state, &agent)?;
            link.follows.insert(follow, tx);
            link.id
        };
        let unfollow = Unfollow { hosted: self.clone(), agent: agent.clone(), link, follow };
        let request = HostRequest::Follow { follow, session: session.to_string(), from_line, tail };
        let followed: Followed = self.ask(&agent, request, ANSWER_WAIT).await?;
        Ok(Follow { followed, events, _unfollow: unfollow })
    }

    /// The session's records before `before_line`, about `limit` of them.
    pub async fn history(self: &Arc<Self>, session: &str, before_line: u64, limit: u64) -> Result<Page> {
        let agent = self.agent_of(session).context("no such session")?;
        self.reach(&agent).await?;
        let request = HostRequest::History { session: session.to_string(), before_line, limit };
        self.ask(&agent, request, ANSWER_WAIT).await
    }

    /// A picture of a record of the session.
    pub async fn image(self: &Arc<Self>, session: &str, line: u64, index: u32) -> Result<Image> {
        let agent = self.agent_of(session).context("no such session")?;
        self.reach(&agent).await?;
        self.ask(&agent, HostRequest::Image { session: session.to_string(), line, index }, ANSWER_WAIT).await
    }

    /// Messages with these words in the sessions of every host on now, or in `session`, and the
    /// sessions that have them where the host can't say which message; none from a host that
    /// can't search.
    pub async fn search(self: &Arc<Self>, query: &str, session: Option<&str>, limit: usize) -> Found {
        let agents: Vec<String> = match session {
            Some(session) => self.agent_of(session).into_iter().collect(),
            None => {
                let state = self.state.lock().unwrap();
                state
                    .agents
                    .iter()
                    .filter(|(id, a)| self.policy.enabled(id) && a.link.is_some())
                    .map(|(id, _)| id.clone())
                    .collect()
            }
        };
        let mut found = Found { messages: Vec::new(), sessions: Vec::new() };
        for agent in agents {
            let request = HostRequest::Search {
                query: query.to_string(),
                session: session.map(str::to_string),
                limit: Some(limit),
            };
            match self.ask::<Found>(&agent, request, SEARCH_WAIT).await {
                Ok(hits) => {
                    found.messages.extend(hits.messages);
                    found.sessions.extend(hits.sessions);
                }
                Err(e) => tracing::debug!(%agent, "agent host didn't search: {e:#}"),
            }
        }
        found
    }

    /// Only the built-in Codex adapter supports changing a host's pins.
    pub async fn pin(&self, session: String, pinned: bool, position: Option<aeon_proto::PinPosition>) -> Result<()> {
        let agent = self.agent_of(&session).context("no such session")?;
        if agent != super::codex::ID {
            bail!("Pin this session in {} on the Mac", self.name(&agent));
        }
        self.ask::<Option<Value>>(&agent, HostRequest::Pin { session, pinned, position }, ANSWER_WAIT).await.map(drop)
    }

    /// Does a client's action to a session of a host's. The mode and the model the host refuses
    /// come to the session's followers as `Refused`, and a compaction's end as `Compacted`, as a
    /// mod's do.
    pub async fn act(self: &Arc<Self>, session: &str, action: DesktopAction) -> Result<()> {
        let agent = self.agent_of(session).context("no such session")?;
        self.reach(&agent).await?;
        let session = session.to_string();
        let request = match action {
            DesktopAction::Message { text, id } => {
                if text.trim().is_empty() {
                    bail!("empty message");
                }
                let message = id.unwrap_or_else(|| format!("aeon-{}", self.next()));
                HostRequest::Prompt { session, message, text, now: false }
            }
            DesktopAction::Interrupt => HostRequest::Cancel { session },
            DesktopAction::Compact => {
                let hosted = self.clone();
                tokio::spawn(async move {
                    let request = HostRequest::Compact { session: session.clone() };
                    let error = hosted
                        .ask::<Option<Value>>(&agent, request, COMPACT_WAIT)
                        .await
                        .err()
                        .map(|e| format!("{e:#}"));
                    if let Some(error) = &error {
                        tracing::info!(%session, %error, "host's session not compacted");
                    }
                    hosted.desktop.emit(DesktopEvent::Compacted { session, error });
                });
                return Ok(());
            }
            DesktopAction::SetMode { mode } => HostRequest::SetMode { session, mode },
            DesktopAction::Override { model, effort, .. } => HostRequest::SetModel { session, model, effort },
            DesktopAction::Decide { .. } => bail!("a decision is answered where it waits"),
        };
        let settings = matches!(request, HostRequest::SetMode { .. } | HostRequest::SetModel { .. });
        let session = match &request {
            HostRequest::SetMode { session, .. } | HostRequest::SetModel { session, .. } => session.clone(),
            _ => String::new(),
        };
        match self.ask::<Option<Value>>(&agent, request, ANSWER_WAIT).await {
            Err(e) if settings => {
                let error = format!("{e:#}");
                tracing::info!(%session, %error, "host's session settings not changed");
                self.desktop.emit(DesktopEvent::Refused { session, error });
                Ok(())
            }
            outcome => outcome.map(drop),
        }
    }

    /// A queued turn failed after the client already received its acknowledgement.
    pub(super) fn queue_failed(&self, session: &str, error: String) {
        self.desktop.emit(DesktopEvent::Refused { session: session.into(), error });
    }

    /// Changes a message that waits for its turn in a session of a host's.
    pub async fn queue(self: &Arc<Self>, session: &str, message: &str, action: QueueAction) -> Result<()> {
        let agent = self.agent_of(session).context("no such session")?;
        self.reach(&agent).await?;
        let request = HostRequest::Queue { session: session.to_string(), message: message.to_string(), action };
        self.ask::<Option<Value>>(&agent, request, ANSWER_WAIT).await.map(drop)
    }

    /// Starts a session of the agent in `cwd` with a first message: its id.
    #[allow(clippy::too_many_arguments)]
    pub async fn create(
        self: &Arc<Self>,
        agent: &str,
        cwd: String,
        message: String,
        text: String,
        mode: Option<String>,
        model: Option<String>,
        effort: Option<String>,
    ) -> Result<String> {
        if !self.policy.enabled(agent) {
            bail!("{} is disabled on this Mac", self.name(agent));
        }
        if !self.state.lock().unwrap().agents.contains_key(agent) {
            bail!("this Mac has no agent {agent}");
        }
        self.reach(agent).await?;
        let request = HostRequest::Create { cwd, message, text, mode, model, effort };
        let created: Created = self.ask(agent, request, ANSWER_WAIT).await?;
        Ok(created.session)
    }

    // MARK: Talking to a host

    /// Makes sure the agent's host is connected, starting it when it said how.
    async fn reach(&self, agent: &str) -> Result<()> {
        let mut joined = self.joined.subscribe();
        let app = {
            let state = self.state.lock().unwrap();
            let entry = state.agents.get(agent).context("no such agent")?;
            if entry.link.is_some() {
                return Ok(());
            }
            entry.known.app().map(str::to_string)
        };
        let name = self.name(agent);
        let Some(bundle_id) = app else { bail!("{name} isn't running on the Mac") };
        tracing::info!(%agent, %bundle_id, "starting the agent's app for its host");
        let started = tokio::process::Command::new("/usr/bin/open")
            .args(["-g", "-j", "-b", &bundle_id])
            .status()
            .await
            .is_ok_and(|s| s.success());
        if !started {
            bail!("{name} couldn't be started on the Mac");
        }
        let arrived = tokio::time::timeout(LAUNCH_WAIT, async {
            loop {
                if self.state.lock().unwrap().agents.get(agent).is_some_and(|a| a.link.is_some()) {
                    return true;
                }
                if joined.changed().await.is_err() {
                    return false;
                }
            }
        })
        .await;
        match arrived {
            Ok(true) => Ok(()),
            _ => bail!("{name} didn't start on the Mac"),
        }
    }

    /// Sends a request to the agent's host and waits for its reply.
    async fn ask<T: serde::de::DeserializeOwned>(
        &self,
        agent: &str,
        request: HostRequest,
        wait: Duration,
    ) -> Result<T> {
        let id = self.next();
        let (tx, rx) = oneshot::channel();
        let link = {
            let mut state = self.state.lock().unwrap();
            let link = live(&mut state, agent)?;
            link.replies.insert(id, tx);
            if link.out.send(DaemonFrame::Request { id, request }).is_err() {
                bail!("{agent} went away");
            }
            link.id
        };
        let name = self.name(agent);
        let reply = match tokio::time::timeout(wait, rx).await {
            Ok(Ok(reply)) => reply,
            Ok(Err(_)) => bail!("{name} on the Mac went away"),
            Err(_) => {
                let mut state = self.state.lock().unwrap();
                if let Some(link) = state.agents.get_mut(agent).and_then(|a| a.link.as_mut()).filter(|l| l.id == link) {
                    link.replies.remove(&id);
                }
                bail!("{name} on the Mac didn't answer")
            }
        };
        let value = reply.map_err(anyhow::Error::msg)?;
        serde_json::from_value(value.unwrap_or(Value::Null)).with_context(|| format!("{name} answered something else"))
    }

    /// Writes a frame to the agent's host, if it is still on the connection `link`.
    fn send(&self, agent: &str, link: u64, frame: DaemonFrame) {
        let state = self.state.lock().unwrap();
        if let Some(l) = state.agents.get(agent).and_then(|a| a.link.as_ref()).filter(|l| l.id == link) {
            let _ = l.out.send(frame);
        }
    }

    // MARK: What a host says

    pub fn codex_socket(&self) -> Option<PathBuf> {
        let state = self.state.lock().unwrap();
        let link = state.agents.get(super::codex::ID)?.link.as_ref()?;
        link.shared_socket.clone()
    }

    /// Serves one host's connection until it closes.
    pub(super) async fn connection(self: Arc<Self>, stream: UnixStream, shared_socket: Option<PathBuf>) {
        let (read, mut write) = stream.into_split();
        let mut reader = FrameReader::new(read);
        let hello = tokio::time::timeout(HELLO_WAIT, reader.next::<HostFrame>()).await;
        let Ok(Ok(Some(HostFrame::Hello { agent, version, plugin, protocol, launch }))) = hello else {
            tracing::warn!("agent host: no hello");
            return;
        };
        let id = self.next();
        let agent_id = agent.id.clone();
        let (out, mut outgoing) = mpsc::unbounded_channel();
        let _ = out.send(DaemonFrame::Welcome { daemon: env!("CARGO_PKG_VERSION").to_string(), protocol: VERSION });
        let replaced = {
            let mut state = self.state.lock().unwrap();
            let link = Link { id, shared_socket, out, replies: HashMap::new(), follows: HashMap::new() };
            match state.agents.get_mut(&agent_id) {
                Some(entry) => {
                    entry.known.agent = agent;
                    entry.known.version = version.clone();
                    entry.known.launch = launch;
                    entry.dirty = true;
                    entry.link.replace(link).map(|old| old.id)
                }
                None => {
                    let known = Known {
                        agent,
                        version: version.clone(),
                        launch,
                        sessions: HashMap::new(),
                        models: Vec::new(),
                        commands: HashMap::new(),
                    };
                    state.agents.insert(agent_id.clone(), Agent { known, link: Some(link), dirty: true });
                    None
                }
            }
        };
        if let Some(old) = replaced {
            tracing::info!(agent = %agent_id, "agent host connected again: the old connection is dropped");
            let _ = old;
        }
        tracing::info!(agent = %agent_id, %version, %plugin, protocol, "agent host connected");
        self.joined.send_modify(|n| *n = n.wrapping_add(1));
        let writing = async {
            while let Some(frame) = outgoing.recv().await {
                if let Err(e) = write_frame(&mut write, &frame).await {
                    tracing::debug!("agent host: {e:#}");
                    break;
                }
            }
        };
        let reading = async {
            loop {
                match reader.next::<HostFrame>().await {
                    Ok(Some(frame)) => self.heard(&agent_id, id, frame),
                    Ok(None) => break,
                    Err(e) => {
                        tracing::warn!(agent = %agent_id, "agent host: {e:#}");
                        break;
                    }
                }
            }
        };
        tokio::select! {
            () = writing => {}
            () = reading => {}
        }
        self.gone(&agent_id, id);
    }

    /// Takes in one frame of a host's.
    fn heard(self: &Arc<Self>, agent: &str, link: u64, frame: HostFrame) {
        match frame {
            HostFrame::Sessions { sessions, removed, full } => self.sessions_changed(agent, sessions, removed, full),
            HostFrame::State { session, state } => {
                let known = {
                    let mut st = self.state.lock().unwrap();
                    let Some(entry) = st.agents.get_mut(agent) else { return };
                    match entry.known.sessions.get_mut(&session) {
                        Some(s) => {
                            s.state = state.clone();
                            true
                        }
                        None => false,
                    }
                };
                if known && self.policy.enabled(agent) {
                    self.desktop.host_state(
                        &session,
                        Some(presence(&state)),
                        state.busy_since_ms,
                        state.external_queue,
                    );
                    self.changed.send_modify(|n| *n = n.wrapping_add(1));
                }
            }
            HostFrame::Records { follow, records } => {
                self.to_follow(agent, link, follow, FollowEvent::Records(records))
            }
            HostFrame::FollowEnded { follow, error } => {
                self.to_follow(agent, link, follow, FollowEvent::Ended(error));
                let mut state = self.state.lock().unwrap();
                if let Some(l) = state.agents.get_mut(agent).and_then(|a| a.link.as_mut()).filter(|l| l.id == link) {
                    l.follows.remove(&follow);
                }
            }
            HostFrame::Decision(decision) => self.decision(agent, link, decision),
            HostFrame::Settled { session, id } => self.desktop.settled(&session, &request_id(agent, &id)),
            HostFrame::Context { session, tokens, window, parts, compact_at } => {
                if self.policy.enabled(agent) {
                    self.desktop.host_context(&session, ContextUsage { tokens, window, parts, compact_at });
                }
            }
            HostFrame::Models { models } => {
                let mut state = self.state.lock().unwrap();
                if let Some(entry) = state.agents.get_mut(agent) {
                    entry.known.models = models;
                    entry.dirty = true;
                }
            }
            HostFrame::Commands { cwd, commands } => {
                let mut state = self.state.lock().unwrap();
                if let Some(entry) = state.agents.get_mut(agent) {
                    entry.known.commands.insert(cwd, commands);
                    entry.dirty = true;
                }
            }
            HostFrame::Reply { id, error, value } => {
                let waiting = {
                    let mut state = self.state.lock().unwrap();
                    state
                        .agents
                        .get_mut(agent)
                        .and_then(|a| a.link.as_mut())
                        .filter(|l| l.id == link)
                        .and_then(|l| l.replies.remove(&id))
                };
                if let Some(waiting) = waiting {
                    let _ = waiting.send(match error {
                        Some(error) => Err(error),
                        None => Ok(value),
                    });
                }
            }
            HostFrame::Hello { .. } => tracing::debug!(%agent, "agent host said hello again"),
            HostFrame::Unknown => tracing::debug!(%agent, "agent host: a frame of a later protocol"),
        }
    }

    /// Takes in the host's sessions, and says what each is doing to `Desktop`.
    fn sessions_changed(&self, agent: &str, sessions: Vec<HostSession>, removed: Vec<String>, full: bool) {
        let (open, closed) = {
            let mut state = self.state.lock().unwrap();
            let Some(entry) = state.agents.get_mut(agent) else { return };
            let mut closed = removed;
            if full {
                let listed: std::collections::HashSet<&str> = sessions.iter().map(|s| s.id.as_str()).collect();
                closed.extend(entry.known.sessions.keys().filter(|id| !listed.contains(id.as_str())).cloned());
            }
            for id in &closed {
                entry.known.sessions.remove(id);
            }
            let open: Vec<(String, SessionState)> = sessions.iter().map(|s| (s.id.clone(), s.state.clone())).collect();
            for session in sessions {
                entry.known.sessions.insert(session.id.clone(), session);
            }
            entry.dirty = true;
            (open, closed)
        };
        if self.policy.enabled(agent) {
            for (session, state) in open {
                self.desktop.host_state(&session, Some(presence(&state)), state.busy_since_ms, state.external_queue);
            }
            for session in closed {
                self.desktop.host_state(&session, None, None, None);
            }
            self.changed.send_modify(|n| *n = n.wrapping_add(1));
        }
    }

    fn to_follow(&self, agent: &str, link: u64, follow: u64, event: FollowEvent) {
        let state = self.state.lock().unwrap();
        if let Some(tx) = state
            .agents
            .get(agent)
            .and_then(|a| a.link.as_ref())
            .filter(|l| l.id == link)
            .and_then(|l| l.follows.get(&follow))
        {
            let _ = tx.send(event);
        }
    }

    /// Holds a decision of the host's for a phone, and gives the host the reply. One that waits
    /// for the daemon alone goes to the agent's window when no phone can have it, or none answered
    /// it in time.
    fn decision(self: &Arc<Self>, agent: &str, link: u64, decision: HostDecision) {
        if !self.policy.enabled(agent) {
            self.send(
                agent,
                link,
                DaemonFrame::Decide { session: decision.session, id: decision.id, reply: Reply::Pass },
            );
            return;
        }
        let request_id = request_id(agent, &decision.id);
        let ask = PermissionAsk {
            request_id: request_id.clone(),
            tool_name: decision.tool_name,
            input: decision.input,
            tool_use_id: decision.call,
            description: decision.reason,
            parent_call: decision.parent_call,
            asked_at_ms: now_ms(),
            tool: decision.tool,
            ask: decision.ask,
        };
        let (session, id, beside) = (decision.session, decision.id, decision.beside);
        let Some(mut answer) = self.desktop.hold(&session, ask, beside) else {
            self.send(agent, link, DaemonFrame::Decide { session, id, reply: Reply::Pass });
            return;
        };
        let hosted = self.clone();
        let agent = agent.to_string();
        tokio::spawn(async move {
            let reply = if beside {
                answer.await.ok()
            } else {
                // While nobody uses the Mac, its window has nobody to answer it either.
                let wait = if hosted.desktop.is_away() { AWAY_WAIT } else { PERMISSION_WAIT };
                match tokio::time::timeout(wait, &mut answer).await {
                    Ok(reply) => reply.ok(),
                    Err(_) => {
                        hosted.desktop.pass(&session, &request_id);
                        answer.await.ok()
                    }
                }
            };
            if let Some(reply) = reply {
                hosted.send(&agent, link, DaemonFrame::Decide { session, id, reply });
            }
        });
    }

    /// A host's connection ended: its sessions close, what waited on it is abandoned.
    fn gone(&self, agent: &str, link: u64) {
        let (sessions, follows) = {
            let mut state = self.state.lock().unwrap();
            let Some(entry) = state.agents.get_mut(agent) else { return };
            if entry.link.as_ref().is_none_or(|l| l.id != link) {
                // Replaced by a newer connection, which has the sessions now.
                return;
            }
            let link = entry.link.take().expect("checked above");
            let sessions: Vec<String> = entry.known.sessions.keys().cloned().collect();
            (sessions, link.follows)
        };
        tracing::info!(%agent, "agent host disconnected");
        for (_, follow) in follows {
            let _ = follow.send(FollowEvent::Ended(None));
        }
        for session in sessions {
            self.desktop.host_state(&session, None, None, None);
        }
        self.save();
        self.changed.send_modify(|n| *n = n.wrapping_add(1));
    }

    /// Writes what changed of what the hosts said.
    fn save(&self) {
        let dirty: Vec<(String, Known)> = {
            let mut state = self.state.lock().unwrap();
            state
                .agents
                .iter_mut()
                .filter(|(_, a)| a.dirty)
                .map(|(id, a)| {
                    a.dirty = false;
                    (id.clone(), a.known.clone())
                })
                .collect()
        };
        for (agent, mut known) in dirty {
            // The owner persists its own queue. Keep message text out of the session cache.
            for session in known.sessions.values_mut() {
                session.state.external_queue = None;
                session.state.hook_control = None;
            }
            let path = self.dir.join(format!("{agent}.json"));
            let written = std::fs::create_dir_all(&self.dir)
                .and_then(|()| serde_json::to_vec(&known).map_err(std::io::Error::other))
                .and_then(|bytes| {
                    let tmp = path.with_extension("json.tmp");
                    std::fs::write(&tmp, bytes)?;
                    std::fs::rename(&tmp, &path)
                });
            if let Err(e) = written {
                tracing::warn!(path = %path.display(), "agent host's sessions not kept: {e:#}");
            }
        }
    }
}

/// Serves hosts on `path` until the daemon stops.
pub async fn serve(hosted: Arc<Hosted>, path: PathBuf) -> Result<()> {
    // Only this daemon (it holds the home's lock) uses this path: a file there is stale.
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).with_context(|| format!("binding {}", path.display()))?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    // The socket file is ours, so its owner is this process's user.
    let uid = {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(&path).ok().map(|m| m.uid())
    };
    let saver = hosted.clone();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(SAVE_EVERY);
        loop {
            tick.tick().await;
            let saver = saver.clone();
            let _ = tokio::task::spawn_blocking(move || saver.save()).await;
        }
    });
    loop {
        let (stream, _) = listener.accept().await?;
        if let (Ok(cred), Some(uid)) = (stream.peer_cred(), uid)
            && cred.uid() != uid
        {
            tracing::warn!(peer_uid = cred.uid(), "agent hosts: refused another user's process");
            continue;
        }
        tokio::spawn(hosted.clone().connection(stream, None));
    }
}

/// The host's link for the agent, or why there is none.
fn live<'a>(state: &'a mut State, agent: &str) -> Result<&'a mut Link> {
    let entry = state.agents.get_mut(agent).context("no such agent")?;
    let name = entry.known.agent.name.clone();
    entry.link.as_mut().with_context(|| format!("{name} isn't running on the Mac"))
}

/// What the daemon calls a host's decision: request ids are unique across the daemon, a host's
/// only within the host.
fn request_id(agent: &str, id: &str) -> String {
    format!("{agent}:{id}")
}

/// A host's session as a client sees it: open on the Mac, in the agent's own window.
fn presence(state: &SessionState) -> DesktopPresence {
    DesktopPresence {
        surface: Some("desktop".into()),
        busy: state.busy,
        compacts: state.external_queue.is_none(),
        settings: state.settings.clone(),
        compacting_since: state.compacting_since_ms,
        steers: state.external_queue.is_none(),
        hook_control: state.hook_control,
        waiting_for: state.waiting_for.clone(),
    }
}

/// A host's session in the list, but for its branch.
fn info(agent: &str, s: &HostSession) -> SessionInfo {
    SessionInfo {
        id: s.id.clone(),
        agent: Some(agent.to_string()),
        project: s.cwd.clone().unwrap_or_default(),
        cwd: s.cwd.clone(),
        title: s.title.clone(),
        last_prompt: s.last_prompt.clone(),
        git_branch: None,
        entrypoint: None,
        updated_at_ms: s.updated_at_ms,
        size_bytes: 0,
        running: false,
        desktop: None,
        busy_since_ms: None,
        last_error: s.last_error.clone(),
        pinned: s.pinned,
        pinned_under: None,
        in_sidebar: agent == super::codex::ID && s.can_pin,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use aeon_proto::DecisionRoute;
    use aeon_proto::decision::{Ask, AskKind, Offer};
    use aeon_proto::timeline::{Item, Tool, ToolKind};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
    use tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf};

    /// A plugin as the daemon hears it.
    struct FakeHost {
        lines: Lines<BufReader<OwnedReadHalf>>,
        write: OwnedWriteHalf,
    }

    impl FakeHost {
        async fn connect(path: &Path) -> Self {
            let (read, write) = UnixStream::connect(path).await.unwrap().into_split();
            Self { lines: BufReader::new(read).lines(), write }
        }

        async fn say(&mut self, frame: HostFrame) {
            let mut line = serde_json::to_vec(&frame).unwrap();
            line.push(b'\n');
            self.write.write_all(&line).await.unwrap();
        }

        async fn hear(&mut self) -> DaemonFrame {
            let line = tokio::time::timeout(Duration::from_secs(5), self.lines.next_line()).await.unwrap().unwrap();
            serde_json::from_str(&line.expect("the daemon closed the connection")).unwrap()
        }
    }

    fn agent() -> AgentInfo {
        AgentInfo {
            id: "dsh".into(),
            name: "DeepSeek Harness".into(),
            product: None,
            short: Some("DSH".into()),
            modes: Vec::new(),
            raises_open: true,
            workspaces: true,
            default_mode: None,
        }
    }

    fn session(id: &str, busy: bool) -> HostSession {
        HostSession {
            id: id.into(),
            cwd: Some("/work/app".into()),
            title: Some("Fix the build".into()),
            updated_at_ms: 1_000,
            state: SessionState { busy, ..Default::default() },
            ..Default::default()
        }
    }

    /// A daemon serving hosts in a folder of its own, and a host connected to it with one
    /// session.
    async fn connected(name: &str, route: DecisionRoute) -> (Arc<Hosted>, Arc<Desktop>, PathBuf, FakeHost) {
        let home = std::env::temp_dir().join(format!("aeon-hosted-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        let desktop = Arc::new(Desktop::new(route));
        let hosted = Arc::new(Hosted::load(&home, desktop.clone(), Arc::new(crate::agents::Policy::allow_all())));
        let path = home.join(aeon_proto::host::SOCKET);
        tokio::spawn(serve(hosted.clone(), path.clone()));
        while !path.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let mut host = FakeHost::connect(&path).await;
        let launch = Some(Launch::MacApp { bundle_id: "com.deepseek.dsh".into() });
        host.say(HostFrame::Hello {
            agent: agent(),
            version: "0.2.2".into(),
            plugin: "0.1.0".into(),
            protocol: 1,
            launch,
        })
        .await;
        host.say(HostFrame::Sessions { sessions: vec![session("s1", true)], removed: Vec::new(), full: true }).await;
        assert!(matches!(host.hear().await, DaemonFrame::Welcome { protocol: 1, .. }));
        for _ in 0..200 {
            if hosted.knows("s1") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        (hosted, desktop, home, host)
    }

    #[tokio::test]
    async fn a_watched_list_reaches_an_old_pin_even_when_only_its_position_changes() {
        let (hosted, _, home, _host) = connected("pins", DecisionRoute::WhileOpen).await;
        let mut old = session("old", false);
        old.updated_at_ms = 10;
        let mut sent = HashMap::new();
        for place in [Some(1), Some(0), None] {
            old.pinned = place;
            hosted.sessions_changed("dsh", vec![old.clone()], vec![], false);
            let mut rows = hosted.pin_changes(&sent);
            assert_eq!(rows.len(), 1);
            let row = rows.pop().unwrap();
            assert_eq!(row.id, "old");
            assert_eq!(row.pinned, place);
            assert!(!row.in_sidebar);
            sent.insert(row.id.clone(), row);
            assert!(hosted.pin_changes(&sent).is_empty());
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[tokio::test]
    async fn a_hosts_sessions_are_open_on_the_mac() {
        let (hosted, desktop, home, mut host) = connected("list", DecisionRoute::WhileOpen).await;
        let listed = hosted.sessions();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].agent.as_deref(), Some("dsh"));
        assert_eq!(listed[0].project, "/work/app");
        let presence = desktop.presence("s1").expect("open, as a session in the agent's window");
        assert!(presence.busy && presence.steers && presence.compacts);
        assert_eq!(hosted.agents(), vec![agent()]);

        // The host doesn't say a session's branch: the list reads it from the session's folder.
        let repo = home.join("repo");
        std::fs::create_dir_all(repo.join(".git")).unwrap();
        std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/fix-login\n").unwrap();
        let in_repo = HostSession { cwd: Some(repo.to_string_lossy().into_owned()), ..session("s2", false) };
        host.say(HostFrame::Sessions { sessions: vec![in_repo], removed: Vec::new(), full: false }).await;
        for _ in 0..200 {
            if hosted.knows("s2") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let branch = |id: &str| hosted.sessions().into_iter().find(|s| s.id == id).and_then(|s| s.git_branch);
        assert_eq!(branch("s2").as_deref(), Some("fix-login"));
        assert_eq!(branch("s1"), None, "a folder outside a repository is on no branch");
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[tokio::test]
    async fn a_follow_sends_the_backlog_then_what_comes() {
        let (hosted, _desktop, home, mut host) = connected("follow", DecisionRoute::WhileOpen).await;
        let following = tokio::spawn({
            let hosted = hosted.clone();
            async move { hosted.follow("s1", None, Some(50)).await }
        });
        let DaemonFrame::Request { id, request: HostRequest::Follow { follow, session, tail, .. } } = host.hear().await
        else {
            panic!("not a follow");
        };
        assert_eq!((session.as_str(), tail), ("s1", Some(50)));
        let said = |line: u64| Record {
            line,
            time: None,
            items: vec![Item::Text { text: format!("line {line}") }],
            meta: Default::default(),
        };
        host.say(HostFrame::Records { follow, records: vec![said(7), said(8)] }).await;
        let value = serde_json::to_value(Followed { first_line: 7, next_line: 9 }).unwrap();
        host.say(HostFrame::Reply { id, error: None, value: Some(value) }).await;
        let mut followed = following.await.unwrap().unwrap();
        assert_eq!(followed.followed, Followed { first_line: 7, next_line: 9 });
        let Some(FollowEvent::Records(backlog)) = followed.events.recv().await else { panic!("no backlog") };
        assert_eq!(backlog.iter().map(|r| r.line).collect::<Vec<_>>(), [7, 8]);
        host.say(HostFrame::Records { follow, records: vec![said(9)] }).await;
        let Some(FollowEvent::Records(live)) = followed.events.recv().await else { panic!("nothing live") };
        assert_eq!(live[0].line, 9);
        drop(followed);
        assert_eq!(host.hear().await, DaemonFrame::Unfollow { follow });
        std::fs::remove_dir_all(&home).unwrap();
    }

    fn decision(id: &str, beside: bool) -> HostDecision {
        HostDecision {
            session: "s1".into(),
            id: id.into(),
            call: Some("call-1".into()),
            parent_call: None,
            tool_name: "bash".into(),
            input: serde_json::json!({"command": "rm -rf build"}),
            tool: Tool {
                name: "bash".into(),
                subject: None,
                kind: ToolKind::Command { command: "rm -rf build".into(), description: None, background: false },
                args: Default::default(),
            },
            ask: Ask { kind: AskKind::Permission, offers: vec![Offer::Allow, Offer::Deny { note: false }] },
            reason: Some("escalate sandbox".into()),
            beside,
        }
    }

    #[tokio::test]
    async fn a_phones_reply_goes_back_to_the_host() {
        let (_hosted, desktop, home, mut host) = connected("reply", DecisionRoute::WhileOpen).await;
        let _watching = desktop.watch("s1");
        host.say(HostFrame::Decision(decision("7", false))).await;
        let mut waiting = Vec::new();
        for _ in 0..200 {
            waiting = desktop.pending("s1");
            if !waiting.is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(waiting[0].request_id, "dsh:7", "a host's ids are its own: the daemon names them by agent");
        assert!(
            desktop.reply("s1", "dsh:7", Reply::Deny { message: Some("no".into()) }).is_err(),
            "the agent reads no note on a denial"
        );
        desktop.reply("s1", "dsh:7", Reply::Allow).unwrap();
        assert_eq!(
            host.hear().await,
            DaemonFrame::Decide { session: "s1".into(), id: "7".into(), reply: Reply::Allow }
        );
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[tokio::test]
    async fn a_decision_no_phone_can_have_goes_to_the_agents_window() {
        let (_hosted, desktop, home, mut host) = connected("pass", DecisionRoute::WhileOpen).await;
        host.say(HostFrame::Decision(decision("8", false))).await;
        assert_eq!(host.hear().await, DaemonFrame::Decide { session: "s1".into(), id: "8".into(), reply: Reply::Pass });
        // Beside the window it waits for a phone all the same, and goes when the window answers.
        host.say(HostFrame::Decision(decision("9", true))).await;
        for _ in 0..200 {
            if !desktop.pending("s1").is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(desktop.pending("s1").len(), 1);
        host.say(HostFrame::Settled { session: "s1".into(), id: "9".into() }).await;
        for _ in 0..200 {
            if desktop.pending("s1").is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(desktop.pending("s1").is_empty());
        std::fs::remove_dir_all(&home).unwrap();
    }

    /// A session's decision makes it wait on the person in the list and for those following it,
    /// as a session of Claude's that waits at the Mac does, until it no longer waits.
    #[tokio::test]
    async fn a_session_waits_while_its_decision_does() {
        let (_hosted, desktop, home, mut host) = connected("waits", DecisionRoute::WhileOpen).await;
        let mut events = desktop.events();
        let waiting_for = || desktop.presences().get("s1").and_then(|p| p.waiting_for.clone());
        /// What the next change of the session's state says it waits on.
        async fn told(events: &mut tokio::sync::broadcast::Receiver<Arc<DesktopEvent>>) -> Option<String> {
            loop {
                let event = tokio::time::timeout(Duration::from_secs(5), events.recv()).await.unwrap().unwrap();
                if let DesktopEvent::State { presence: Some(presence), .. } = &*event {
                    return presence.waiting_for.clone();
                }
            }
        }
        assert_eq!(waiting_for(), None);
        let mut questions = decision("q", true);
        questions.ask = Ask { kind: AskKind::Questions, offers: vec![Offer::Answers] };
        host.say(HostFrame::Decision(questions)).await;
        assert_eq!(told(&mut events).await.as_deref(), Some("questions"));
        assert_eq!(waiting_for().as_deref(), Some("questions"), "the list says it too");
        assert_eq!(desktop.presence("s1").unwrap().waiting_for.as_deref(), Some("questions"));

        // What the agent says it waits on in its window stands over the decisions.
        let state = SessionState { busy: true, waiting_for: Some("sandbox".into()), ..Default::default() };
        host.say(HostFrame::State { session: "s1".into(), state }).await;
        assert_eq!(told(&mut events).await.as_deref(), Some("sandbox"));
        host.say(HostFrame::State { session: "s1".into(), state: SessionState { busy: true, ..Default::default() } })
            .await;
        assert_eq!(told(&mut events).await.as_deref(), Some("questions"));

        host.say(HostFrame::Settled { session: "s1".into(), id: "q".into() }).await;
        assert_eq!(told(&mut events).await, None, "answered at the agent's window, it waits no more");
        assert_eq!(waiting_for(), None);
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[tokio::test]
    async fn a_host_gone_closes_its_sessions_and_keeps_them_listed() {
        let (hosted, desktop, home, host) = connected("gone", DecisionRoute::WhileOpen).await;
        let _watching = desktop.watch("s1");
        assert_eq!(hosted.starts("s1"), None, "its host is up");
        drop(host);
        for _ in 0..200 {
            if desktop.presence("s1").is_none() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(desktop.presence("s1").is_none(), "closed with its host");
        assert!(!hosted.online("s1"));
        // A client that opens it now waits for the agent's app, which only a Mac opens.
        let starts = cfg!(target_os = "macos").then(|| "dsh".to_string());
        assert_eq!(hosted.starts("s1"), starts);
        let again = Hosted::load(
            &home,
            Arc::new(Desktop::new(DecisionRoute::WhileOpen)),
            Arc::new(crate::agents::Policy::allow_all()),
        );
        assert_eq!(again.sessions().len(), 1, "listed while the host is down, as it last said");
        assert_eq!(again.agents(), vec![agent()]);
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[tokio::test]
    async fn disabled_agent_is_hidden_until_enabled_again() {
        let home = std::env::temp_dir().join(format!("aeon-hosted-policy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        let store = crate::store::Store::open(Some(home.clone())).unwrap();
        store.set_agent_enabled("dsh", false).unwrap();
        let policy = Arc::new(crate::agents::Policy::new(store.clone(), None));
        let desktop = Arc::new(Desktop::new(DecisionRoute::WhileOpen));
        let hosted = Arc::new(Hosted::load(&home, desktop.clone(), policy));
        let path = home.join(aeon_proto::host::SOCKET);
        tokio::spawn(serve(hosted.clone(), path.clone()));
        while !path.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let mut host = FakeHost::connect(&path).await;
        host.say(HostFrame::Hello {
            agent: agent(),
            version: "0.2.2".into(),
            plugin: "0.1.0".into(),
            protocol: 1,
            launch: None,
        })
        .await;
        host.say(HostFrame::Sessions { sessions: vec![session("s1", true)], removed: Vec::new(), full: true }).await;
        assert!(matches!(host.hear().await, DaemonFrame::Welcome { protocol: 1, .. }));
        for _ in 0..200 {
            if hosted.any_agent_of("s1").is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(hosted.agents().is_empty());
        assert!(hosted.sessions().is_empty());
        assert!(!hosted.knows("s1"));
        assert!(desktop.presence("s1").is_none());
        assert!(hosted.create("dsh", "/work/app".into(), "m1".into(), "hi".into(), None, None, None).await.is_err());

        store.set_agent_enabled("dsh", true).unwrap();
        hosted.sync_policy();
        assert_eq!(hosted.agents(), vec![agent()]);
        assert_eq!(hosted.sessions().len(), 1);
        assert!(hosted.knows("s1"));
        assert!(desktop.presence("s1").is_some());
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[tokio::test]
    async fn status_snapshot_respects_policy_connection_and_busy_count() {
        let home = std::env::temp_dir().join(format!("aeon-hosted-snapshot-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        let store = crate::store::Store::open(Some(home.clone())).unwrap();
        let policy = Arc::new(crate::agents::Policy::new(store.clone(), None));
        let desktop = Arc::new(Desktop::new(DecisionRoute::WhileOpen));
        let hosted = Arc::new(Hosted::load(&home, desktop.clone(), policy));
        let path = home.join(aeon_proto::host::SOCKET);
        tokio::spawn(serve(hosted.clone(), path.clone()));
        while !path.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let mut host = FakeHost::connect(&path).await;
        host.say(HostFrame::Hello {
            agent: agent(),
            version: "0.2.2".into(),
            plugin: "0.1.0".into(),
            protocol: 1,
            launch: None,
        })
        .await;
        host.say(HostFrame::Sessions {
            sessions: vec![session("s1", true), session("s2", false)],
            removed: Vec::new(),
            full: true,
        })
        .await;
        assert!(matches!(host.hear().await, DaemonFrame::Welcome { protocol: 1, .. }));
        for _ in 0..200 {
            if hosted.online("s1") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(hosted.status_snapshot(&desktop.presences()), vec![("dsh".to_string(), true, 2, 1)]);

        // Disabling the agent excludes it from the snapshot even while still connected.
        store.set_agent_enabled("dsh", false).unwrap();
        assert!(hosted.status_snapshot(&desktop.presences()).is_empty());

        // Re-enabling and disconnecting reports connected=false and busy=0.
        store.set_agent_enabled("dsh", true).unwrap();
        drop(host);
        for _ in 0..200 {
            if !hosted.online("s1") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(hosted.status_snapshot(&desktop.presences()), vec![("dsh".to_string(), false, 2, 0)]);
        std::fs::remove_dir_all(&home).unwrap();
    }
}
