//! The built-in Codex host. A shared App Server can have several clients, including
//! Desktop. A private app-server sees the same saved threads but must not take the writer
//! lock just because a phone opened a chat.

mod control;
mod decision;
mod external;
pub(crate) mod hook;
mod patch;
mod pins;
mod rpc;
mod timeline;

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use aeon_proto::agent::{AgentInfo, AgentMode, ModeKind};
use aeon_proto::host::{
    Created, DaemonFrame, Followed, Found, HostFrame, HostRequest, HostSession, Page, QueueAction, VERSION,
};
use aeon_proto::{DesktopSettings, FrameReader, ModelOption, SlashCommand, write_frame};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use tokio::net::{UnixStream, unix::OwnedWriteHalf};
use tokio::time::{Instant, sleep};

use super::{Policy, hosted::Hosted};
use crate::{search, store::now_ms};
use decision::Pending;
use rpc::Rpc;
use timeline::Timeline;

pub const ID: &str = "codex";

fn string(value: &Value) -> Option<String> {
    value.as_str().filter(|s| !s.is_empty()).map(str::to_owned)
}

fn array(value: &Value) -> &[Value] {
    value.as_array().map(Vec::as_slice).unwrap_or_default()
}

fn agent() -> AgentInfo {
    let mode = |id: &str, kind, rank| AgentMode {
        id: id.into(),
        kind,
        title: id.into(),
        rank: Some(rank),
        offered: true,
        description: None,
    };
    AgentInfo {
        id: ID.into(),
        name: "Codex".into(),
        short: None,
        product: None,
        modes: vec![
            mode("read-only", ModeKind::Ask, 0),
            mode("workspace-write", ModeKind::AcceptEdits, 1),
            AgentMode { offered: false, ..mode("configured", ModeKind::Other, 2) },
        ],
        raises_open: true,
        workspaces: false,
        default_mode: Some("workspace-write".into()),
    }
}

fn models(data: &[Value]) -> Vec<ModelOption> {
    let mut models: Vec<_> = data
        .iter()
        .filter(|m| m["hidden"] != true)
        .filter_map(|m| {
            let value = string(&m["model"]).or_else(|| string(&m["id"]))?;
            Some(ModelOption {
                display_name: string(&m["displayName"]).unwrap_or_else(|| value.clone()),
                description: string(&m["description"]).unwrap_or_default(),
                short_name: None,
                more: false,
                fast_mode: false,
                is_default: false,
                resolved_model: None,
                value,
                effort_levels: array(&m["supportedReasoningEfforts"])
                    .iter()
                    .filter_map(|e| string(&e["reasoningEffort"]))
                    .collect(),
                default_effort: string(&m["defaultReasoningEffort"]),
            })
        })
        .collect();
    if let Some(mut default) = data
        .iter()
        .find(|m| m["isDefault"] == true)
        .and_then(|m| models.iter().find(|o| m["model"] == o.value))
        .or(models.first())
        .cloned()
    {
        default.is_default = true;
        default.resolved_model = Some(std::mem::replace(&mut default.value, "default".into()));
        models.insert(0, default);
    }
    models
}

/// A new socket is picked up between turns so a private server needn't be restarted
/// during a run. Disabling Codex drops the link and the child process at once.
pub async fn run(hosted: Arc<Hosted>, policy: Arc<Policy>, aeon_home: PathBuf) {
    loop {
        while !policy.enabled(ID) {
            sleep(Duration::from_secs(1)).await;
        }
        let disabled = async {
            while policy.enabled(ID) {
                sleep(Duration::from_secs(1)).await;
            }
        };
        tokio::select! {
            () = disabled => continue,
            result = connect(&hosted, aeon_home.clone()) => if let Err(e) = result {
                tracing::warn!("Codex adapter: {e:#}");
            }
        }
        sleep(Duration::from_secs(3)).await;
    }
}

async fn connect(hosted: &Arc<Hosted>, aeon_home: PathBuf) -> Result<()> {
    let socket = rpc::socket();
    let (rpc, version) = Rpc::open(socket.clone()).await?;
    serve(hosted, aeon_home, socket, rpc, version, rpc::home()).await
}

async fn serve(
    hosted: &Arc<Hosted>,
    aeon_home: PathBuf,
    socket: Option<PathBuf>,
    rpc: Rpc,
    version: String,
    home: Option<PathBuf>,
) -> Result<()> {
    // Use the same framed host connection and disconnect cleanup as an external plugin.
    let (server, client) = UnixStream::pair()?;
    tokio::spawn(hosted.clone().connection(server, socket.clone()));
    let (read, write) = client.into_split();
    let mut reader = FrameReader::new(read);
    let mut host = Host {
        hosted: hosted.clone(),
        rpc,
        write,
        uploads: crate::uploads::dir(&aeon_home),
        writer_dir: home.as_ref().map(|dir| dir.join("thread-writer-locks")),
        pins: pins::Pins::default(),
        sessions: HashMap::new(),
        follows: HashMap::new(),
        pending: HashMap::new(),
        files: HashMap::new(),
    };
    host.send(HostFrame::Hello {
        agent: agent(),
        version,
        plugin: env!("CARGO_PKG_VERSION").into(),
        protocol: VERSION,
        launch: None,
    })
    .await?;
    host.list(true, home.as_deref()).await?;
    host.catalog().await?;
    let mut permissions = hook::listen(&aeon_home);
    let period = if host.rpc.shared() { 1 } else { 4 };
    let mut poll = tokio::time::interval(Duration::from_secs(period));
    poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    poll.tick().await;
    let mut rounds = 0;
    loop {
        tokio::select! {
            Some(request) = permissions.recv() => host.on_hook(request).await,
            message = host.rpc.next() => host.event(message?).await?,
            frame = reader.next::<DaemonFrame>() => host.handle(frame?.context("agent link closed")?).await?,
            _ = poll.tick() => {
                if socket != rpc::socket() && !host.sessions.values().any(|s| s.info.state.busy) {
                    return Ok(());
                }
                rounds += period;
                host.list(rounds % 60 == 0, home.as_deref().filter(|_| rounds % 4 == 0)).await?;
                if rounds % 600 == 0 {
                    host.catalog().await?;
                }
                if rounds % 4 == 0 {
                    host.refresh().await?;
                }
            }
        }
    }
}

#[derive(Default)]
struct Session {
    info: HostSession,
    /// Only a thread this connection started or resumed sends item events.
    attached: bool,
    loaded: bool,
    turn: Option<String>,
    external_turn: Option<String>,
    controls: control::Controls,
    log: Option<Timeline>,
    queue: VecDeque<(String, String)>,
    mode: Option<String>,
    compact_request: Option<u64>,
}

impl Session {
    fn settings(&mut self) -> &mut DesktopSettings {
        self.info.state.settings.get_or_insert_with(|| DesktopSettings {
            mode: Some("configured".into()),
            sets_mode: true,
            ..DesktopSettings::default()
        })
    }

    fn update(&mut self, t: &Value) {
        self.info.id = string(&t["id"]).unwrap_or_default();
        self.info.cwd = string(&t["cwd"]);
        self.info.title = string(&t["name"]);
        self.info.last_prompt = string(&t["preview"]);
        self.info.updated_at_ms = t["updatedAt"].as_u64().unwrap_or_default().saturating_mul(1000);
        self.loaded = matches!(t["status"]["type"].as_str(), Some("idle" | "active"));
        if self.loaded {
            self.clear_controls();
            self.external_turn = None;
            self.info.state.external_queue = None;
        }
        if !self.attached && !self.external() {
            self.info.state.busy = t["status"]["type"] == "active";
            self.info.state.waiting_for = array(&t["status"]["activeFlags"]).first().and_then(string);
            let settings = self.settings();
            settings.model = string(&t["model"]);
            settings.effort = string(&t["reasoningEffort"]);
        }
    }

    fn attached(&mut self, result: &Value) {
        self.info.state.waiting_for = None;
        self.external_turn = None;
        self.info.state.external_queue = None;
        self.clear_controls();
        self.attached = true;
        self.loaded = true;
        let settings = self.settings();
        settings.model = string(&result["model"]);
        settings.effort = string(&result["reasoningEffort"]);
        if self.mode.is_none() {
            self.sandbox(&result["sandbox"]);
        }
    }

    fn sandbox(&mut self, policy: &Value) {
        self.settings().mode = match policy["type"].as_str() {
            Some("workspaceWrite") => Some("workspace-write".into()),
            Some("readOnly") => Some("read-only".into()),
            _ => Some("configured".into()),
        };
    }
}

struct Host {
    hosted: Arc<Hosted>,
    rpc: Rpc,
    write: OwnedWriteHalf,
    uploads: PathBuf,
    writer_dir: Option<PathBuf>,
    pins: pins::Pins,
    sessions: HashMap<String, Session>,
    follows: HashMap<u64, String>,
    pending: HashMap<String, Pending>,
    files: HashMap<(String, String), Value>,
}

impl Host {
    async fn handle(&mut self, frame: DaemonFrame) -> Result<()> {
        match frame {
            DaemonFrame::Request { id, request } => {
                // The host contract acknowledges compaction when the turn ends.
                // App Server acknowledges thread/compact/start as soon as it starts.
                if let HostRequest::Compact { session } = &request {
                    match self.compact(session).await {
                        Ok(()) => self.sessions.get_mut(session).unwrap().compact_request = Some(id),
                        Err(e) => {
                            self.send(HostFrame::Reply { id, value: None, error: Some(format!("{e:#}")) }).await?
                        }
                    }
                    return Ok(());
                }
                let (value, error) = match self.request(request).await {
                    Ok(value) => (Some(value), None),
                    Err(e) => (None, Some(format!("{e:#}"))),
                };
                self.send(HostFrame::Reply { id, value, error }).await?;
            }
            DaemonFrame::Decide { session, id, reply } => {
                if let Some(p) = self.pending.remove(&id)
                    && p.session == session
                {
                    self.rpc.send(json!({"id": p.id, "result": p.answer(reply)})).await?;
                }
            }
            DaemonFrame::Unfollow { follow } => {
                if let Some(id) = self.follows.remove(&follow)
                    && !self.follows.values().any(|s| s == &id)
                    && let Some(s) = self.sessions.get_mut(&id)
                {
                    s.log = None;
                    self.release(&id).await;
                }
            }
            _ => {}
        }
        Ok(())
    }

    async fn send(&mut self, frame: HostFrame) -> Result<()> {
        write_frame(&mut self.write, &frame).await
    }

    async fn catalog(&mut self) -> Result<()> {
        if let Ok(data) = self.rpc.pages("model/list", json!({"limit":100})).await {
            self.send(HostFrame::Models { models: models(&data) }).await?;
        }
        self.send(HostFrame::Commands {
            cwd: String::new(),
            commands: vec![SlashCommand { name: "compact".into(), description: String::new(), argument_hint: None }],
        })
        .await
    }

    async fn list(&mut self, full: bool, pins_home: Option<&std::path::Path>) -> Result<()> {
        let params = json!({"limit":100,"sortKey":"updated_at","modelProviders":[],"currentAccountOnly":true,
            "sourceKinds":["cli","vscode","appServer","exec"],"useStateDbOnly":!full});
        let data = if full {
            self.rpc.pages("thread/list", params).await?
        } else {
            let mut page = self.rpc.call("thread/list", params).await?;
            std::mem::take(page["data"].as_array_mut().context("missing thread list")?)
        };
        let mut seen = HashSet::new();
        let mut changed = HashSet::new();
        let mut active = vec![];
        for t in data {
            let Some(id) = string(&t["id"]) else { continue };
            if t["ephemeral"] == true || !seen.insert(id.clone()) {
                continue;
            }
            let s = self.sessions.entry(id.clone()).or_default();
            let before = s.info.clone();
            s.update(&t);
            if !s.attached && !s.loaded {
                let _ = self.observe(&id).await;
            }
            let s = &self.sessions[&id];
            if self.rpc.shared() && s.info.state.busy && !s.attached && !s.external() {
                active.push(s.info.id.clone());
            }
            if s.info != before {
                changed.insert(id);
            }
        }
        let mut removed = vec![];
        if full {
            self.sessions.retain(|id, s| {
                if seen.contains(id) || s.attached {
                    return true;
                }
                removed.push(id.clone());
                false
            });
        }
        let closed: Vec<_> =
            self.follows.iter().filter(|(_, id)| !self.sessions.contains_key(*id)).map(|(follow, _)| *follow).collect();
        for follow in closed {
            self.follows.remove(&follow);
            self.send(HostFrame::FollowEnded { follow, error: None }).await?;
        }
        if full || pins_home.is_some() {
            self.read_pins(pins_home, full).await;
        }
        changed.extend(self.pins.apply(&mut self.sessions));
        if !changed.is_empty() || !removed.is_empty() || full {
            let sessions = if full {
                self.sessions.values().map(|s| s.info.clone()).collect()
            } else {
                changed.iter().map(|id| self.sessions[id].info.clone()).collect()
            };
            self.send(HostFrame::Sessions { sessions, removed, full }).await?;
        }
        // A shared server can replay pending approvals when we subscribe. This also
        // reaches a phone on the session list, before it opens the chat.
        for id in active {
            let _ = self.attach_active(&id).await;
        }
        Ok(())
    }

    async fn state(&mut self, id: &str) -> Result<()> {
        let state = self.sessions[id].info.state.clone();
        self.send(HostFrame::State { session: id.into(), state }).await
    }

    async fn resume(&mut self, id: &str) -> Result<()> {
        let s = self.sessions.get_mut(id).context("unknown Codex thread")?;
        if !s.attached {
            // Never fork, force a takeover, or override another client's thread settings.
            let reply = self.rpc.call("thread/resume", json!({"threadId":id,"excludeTurns":true})).await?;
            ensure!(reply["thread"]["id"] == id, "Codex resumed a different thread");
            s.attached(&reply);
            self.state(id).await?;
        }
        Ok(())
    }

    /// A notification action can arrive without a chat subscription. Never guess which
    /// turn Stop or Send Now refers to, or take over a thread in another process.
    async fn attach_active(&mut self, id: &str) -> Result<()> {
        let s = self.sessions.get(id).context("unknown Codex thread")?;
        if !self.rpc.shared() || s.turn.is_some() {
            return Ok(());
        }
        if !s.info.state.busy {
            // Desktop may have started a turn since the last list. Do not turn a
            // queued message into a second turn or reject Stop in that interval.
            let reply = self.rpc.call("thread/read", json!({"threadId":id,"includeTurns":false})).await?;
            if reply["thread"]["status"]["type"] != "active" {
                return Ok(());
            }
        }
        self.resume(id).await?;
        let page = self
            .rpc
            .call(
                "thread/turns/list",
                json!({
                    "threadId": id, "sortDirection": "desc", "limit": 1,
                }),
            )
            .await?;
        if page["data"][0]["status"] == "inProgress" {
            let s = self.sessions.get_mut(id).unwrap();
            s.turn = string(&page["data"][0]["id"]);
            s.info.state.busy = true;
            s.info.state.busy_since_ms = page["data"][0]["startedAt"].as_u64().map(|t| t.saturating_mul(1000));
            self.state(id).await?;
        } else {
            // The other client finished between thread/list and our subscription.
            self.sessions.get_mut(id).unwrap().info.state.busy = false;
            self.state(id).await?;
            self.release(id).await;
        }
        Ok(())
    }

    async fn release(&mut self, id: &str) {
        let Some(s) = self.sessions.get_mut(id) else { return };
        if s.attached
            && !s.info.state.busy
            && s.queue.is_empty()
            && (!self.rpc.shared() || s.log.is_none())
            && self.rpc.call("thread/unsubscribe", json!({"threadId":id})).await.is_ok()
        {
            s.attached = false;
            s.loaded = false;
        }
    }

    async fn read(&mut self, id: &str) -> Result<Timeline> {
        // Drop the raw JSON of each page, especially its images, before reading another.
        let session = self.sessions.get(id).context("unknown Codex thread")?;
        let mut log = Timeline::default();
        let mut params = json!({"threadId":id,"itemsView":"full","sortDirection":"asc","limit":16});
        loop {
            let page = self.rpc.call("thread/turns/list", params.clone()).await?;
            let turns = page["data"].as_array().context("missing Codex turns")?;
            for turn in turns {
                session.record(&mut log, turn);
            }
            if let Some(cursor) = page["nextCursor"].as_str() {
                ensure!(params["cursor"] != cursor, "repeated Codex cursor");
                params["cursor"] = json!(cursor);
                continue;
            }
            if let Some(s) = self.sessions.get_mut(id)
                && s.attached
                && let Some(last) = turns.last()
                && last["status"] == "inProgress"
            {
                s.turn = string(&last["id"]);
                s.info.state.busy = true;
                s.info.state.busy_since_ms = last["startedAt"].as_u64().map(|t| t.saturating_mul(1000));
            }
            return Ok(log);
        }
    }

    async fn records(&mut self, follow: u64, from: usize) -> Result<()> {
        let id = &self.follows[&follow];
        let log = self.sessions[id].log.as_ref().context("no Codex history")?;
        for chunk in log.records[from..].chunks(32) {
            write_frame(&mut self.write, &HostFrame::Records { follow, records: chunk.to_vec() }).await?;
        }
        Ok(())
    }

    async fn broadcast(&mut self, id: &str, from: usize) -> Result<()> {
        let followers: Vec<_> = self.follows.iter().filter(|(_, s)| *s == id).map(|(n, _)| *n).collect();
        for follow in followers {
            self.records(follow, from).await?;
        }
        Ok(())
    }

    /// Saved threads held by another process have no event stream here. Tail them read-only
    /// until the shared daemon has them, or a person sends the next message.
    async fn refresh(&mut self) -> Result<()> {
        let ids: HashSet<_> = self.follows.values().cloned().collect();
        for id in ids {
            let Some(s) = self.sessions.get(&id) else { continue };
            if s.attached {
                continue;
            }
            if self.rpc.shared() && s.loaded {
                let _ = self.resume(&id).await;
            }
            let Ok(page) = self
                .rpc
                .call("thread/turns/list", json!({"threadId":id,"itemsView":"full","sortDirection":"desc","limit":4}))
                .await
            else {
                continue;
            };
            let _ = self.sync_external(&id).await;
            let s = self.sessions.get_mut(&id).unwrap();
            let Some(mut log) = s.log.take() else { continue };
            let before = log.records.len();
            for turn in array(&page["data"]).iter().rev() {
                s.record(&mut log, turn);
            }
            let changed = log.records.len() > before;
            s.log = Some(log);
            if changed {
                self.broadcast(&id, before).await?;
            }
        }
        Ok(())
    }

    async fn request(&mut self, request: HostRequest) -> Result<Value> {
        match request {
            HostRequest::Pin { session, pinned, position } => {
                self.pin(&session, pinned, position).await?;
            }
            HostRequest::Follow { follow, session, from_line, tail } => {
                let s = self.sessions.get(&session).context("unknown Codex thread")?;
                if self.rpc.shared() && s.loaded && !s.attached {
                    let _ = self.resume(&session).await;
                }
                self.follows.insert(follow, session.clone());
                let _ = self.sync_external(&session).await;
                if self.sessions[&session].log.is_none() {
                    let log = match self.read(&session).await {
                        Ok(log) => log,
                        Err(error) => {
                            self.follows.remove(&follow);
                            return Err(error);
                        }
                    };
                    self.sessions.get_mut(&session).unwrap().log = Some(log);
                    self.state(&session).await?;
                }
                let next = self.sessions[&session].log.as_ref().unwrap().records.len() as u64;
                let first = from_line.unwrap_or_else(|| next.saturating_sub(tail.unwrap_or(next))).min(next);
                self.records(follow, first as usize).await?;
                return Ok(json!(Followed { first_line: first, next_line: next }));
            }
            HostRequest::History { session, before_line, limit } => {
                let saved;
                let log = match self.sessions.get(&session).and_then(|s| s.log.as_ref()) {
                    Some(log) => log,
                    None => {
                        saved = self.read(&session).await?;
                        &saved
                    }
                };
                let end = before_line.min(log.records.len() as u64);
                let start = end.saturating_sub(limit);
                return Ok(json!(Page {
                    from_line: start,
                    records: log.records[start as usize..end as usize].to_vec()
                }));
            }
            HostRequest::Image { session, line, index } => {
                if let Some(log) = self.sessions.get(&session).and_then(|s| s.log.as_ref()) {
                    return Ok(json!(log.image(line, index)?));
                }
                return Ok(json!(self.read(&session).await?.image(line, index)?));
            }
            HostRequest::Search { query, session, limit } => {
                let until = Instant::now() + search::BUDGET;
                let words = search::Query::new(&query)?;
                let limit = limit.unwrap_or(search::LIMIT).min(search::MAX_LIMIT);
                let mut ids: Vec<_> = self
                    .sessions
                    .iter()
                    .filter(|(id, _)| session.as_ref().is_none_or(|s| s == *id))
                    .map(|(id, s)| (s.info.updated_at_ms, id.clone()))
                    .collect();
                ids.sort_unstable_by(|a, b| b.cmp(a));
                let mut messages = vec![];
                for (_, id) in ids {
                    if messages.len() >= limit || Instant::now() >= until {
                        break;
                    }
                    let left = (limit - messages.len()).min(if session.is_some() { limit } else { 5 });
                    if let Some(log) = &self.sessions[&id].log {
                        messages.extend(log.search(&id, &words, left));
                    } else if let Ok(Ok(log)) = tokio::time::timeout_at(until, self.read(&id)).await {
                        messages.extend(log.search(&id, &words, left));
                    }
                }
                return Ok(json!(Found { messages, sessions: vec![] }));
            }
            HostRequest::Create { cwd, message, text, mode, model, effort } => {
                ensure!(!text.trim().is_empty(), "empty message");
                let sandbox = mode.as_deref().unwrap_or("workspace-write");
                ensure!(matches!(sandbox, "workspace-write" | "read-only"), "unknown Codex sandbox");
                let result = self
                    .rpc
                    .call(
                        "thread/start",
                        json!({"cwd":cwd,"sandbox":sandbox,"approvalPolicy":"on-request","model":model}),
                    )
                    .await?;
                let session = string(&result["thread"]["id"]).context("missing Codex thread id")?;
                let s = self.sessions.entry(session.clone()).or_default();
                s.update(&result["thread"]);
                s.attached(&result);
                s.mode = Some(sandbox.into());
                self.send(HostFrame::Sessions {
                    sessions: vec![self.sessions[&session].info.clone()],
                    removed: vec![],
                    full: false,
                })
                .await?;
                self.start(&session, &message, &text, effort).await?;
                return Ok(json!(Created { session }));
            }
            HostRequest::Prompt { session, message, text, now } => {
                self.sync_external(&session).await?;
                if self.sessions[&session].external() {
                    ensure!(!now && text.trim() != "/compact", "only Desktop controls this turn");
                    self.enqueue(&session, &message, &text).await?;
                    return Ok(Value::Null);
                }
                self.attach_active(&session).await?;
                let s = self.sessions.get_mut(&session).context("unknown Codex thread")?;
                if text.trim() == "/compact" {
                    self.compact(&session).await?;
                } else if now {
                    self.steer(&session, &message, &text).await?;
                } else if s.info.state.busy {
                    ensure!(s.attached && s.turn.is_some(), "Codex is running in another client");
                    s.queue.push_back((message, text));
                } else {
                    self.start(&session, &message, &text, None).await?;
                }
            }
            HostRequest::Queue { session, message, action } => {
                if self.sessions.get(&session).is_some_and(Session::external) {
                    self.change_submission(&session, &message, action).await?;
                    return Ok(Value::Null);
                }
                let s = self.sessions.get_mut(&session).context("unknown Codex thread")?;
                let index = s.queue.iter().position(|(id, _)| id == &message).context("message no longer queued")?;
                match action {
                    QueueAction::Edit { text } => s.queue[index].1 = text,
                    QueueAction::Remove => {
                        s.queue.remove(index);
                    }
                    QueueAction::Steer => {
                        let text = s.queue[index].1.clone();
                        self.steer(&session, &message, &text).await?;
                        self.sessions.get_mut(&session).unwrap().queue.remove(index);
                    }
                }
            }
            HostRequest::Cancel { session } => {
                if self.sessions.get(&session).is_some_and(Session::external) {
                    self.stop_external(&session).await?;
                    return Ok(Value::Null);
                }
                self.attach_active(&session).await?;
                let turn = self
                    .sessions
                    .get(&session)
                    .and_then(|s| s.turn.as_ref())
                    .context("no active Codex turn on this server")?;
                self.rpc.call("turn/interrupt", json!({"threadId":session,"turnId":turn})).await?;
            }
            HostRequest::Compact { .. } => unreachable!("handled before dispatch"),
            HostRequest::SetMode { session, mode } => {
                ensure!(matches!(mode.as_str(), "workspace-write" | "read-only"), "unknown Codex sandbox");
                let s = self.sessions.get_mut(&session).context("unknown Codex thread")?;
                ensure!(!s.external(), "only Desktop controls this thread");
                s.settings().mode = Some(mode.clone());
                s.mode = Some(mode);
                self.state(&session).await?;
            }
            HostRequest::SetModel { session, model, effort } => {
                let s = self.sessions.get_mut(&session).context("unknown Codex thread")?;
                ensure!(!s.external(), "only Desktop controls this thread");
                let settings = s.settings();
                settings.override_model = model;
                settings.override_effort = effort;
                self.state(&session).await?;
            }
            HostRequest::Unknown => bail!("unknown Codex request"),
        }
        Ok(Value::Null)
    }

    async fn start(&mut self, id: &str, message: &str, text: &str, effort: Option<String>) -> Result<()> {
        self.resume(id).await?;
        let s = self.sessions.get_mut(id).unwrap();
        let mut params =
            json!({"threadId":id,"clientUserMessageId":message,"input":timeline::input(text,&self.uploads)});
        if let Some(model) = &s.settings().override_model {
            params["model"] = json!(model);
        }
        if let Some(level) = effort.or_else(|| s.settings().override_effort.clone()) {
            params["effort"] = json!(level);
        }
        if let Some(mode) = &s.mode {
            params["sandboxPolicy"] = json!({"type":if mode=="read-only"{"readOnly"}else{"workspaceWrite"}});
            params["approvalPolicy"] = json!("on-request");
        }
        let result = match self.rpc.call("turn/start", params).await {
            Ok(r) => r,
            Err(e) => {
                self.release(id).await;
                return Err(e);
            }
        };
        s.turn = string(&result["turn"]["id"]);
        s.info.state.busy = true;
        s.info.state.busy_since_ms = Some(now_ms());
        s.info.last_error = None;
        self.state(id).await
    }

    async fn steer(&mut self, id: &str, message: &str, text: &str) -> Result<()> {
        let turn = self.sessions.get(id).and_then(|s| s.turn.as_ref()).context("no active Codex turn")?;
        self.rpc
            .call(
                "turn/steer",
                json!({"threadId":id,"expectedTurnId":turn,
            "clientUserMessageId":message,"input":timeline::input(text,&self.uploads)}),
            )
            .await?;
        Ok(())
    }

    async fn compact(&mut self, id: &str) -> Result<()> {
        let s = self.sessions.get(id).context("unknown Codex thread")?;
        ensure!(!s.external() && !s.info.state.busy, "Codex is busy");
        self.resume(id).await?;
        if let Err(e) = self.rpc.call("thread/compact/start", json!({"threadId":id})).await {
            self.release(id).await;
            return Err(e);
        }
        let state = &mut self.sessions.get_mut(id).unwrap().info.state;
        state.compacting_since_ms = Some(now_ms());
        state.busy = true;
        self.state(id).await
    }

    async fn event(&mut self, message: Value) -> Result<()> {
        let Some(method) = message["method"].as_str() else { return Ok(()) };
        let p = &message["params"];
        let id = p["threadId"].as_str().unwrap_or_default();
        if message.get("id").is_some() {
            let file = self.files.get(&(id.to_string(), string(&p["itemId"]).unwrap_or_default()));
            if self.sessions.get(id).is_some_and(|s| s.attached)
                && let Some((pending, decision)) = Pending::new(&message, file)
            {
                self.pending.insert(decision.id.clone(), pending);
                self.send(HostFrame::Decision(decision)).await?;
            } else if !self.rpc.shared() {
                self.rpc.send(decision::unsupported(&message)).await?;
            }
            return Ok(());
        }
        let Some(s) = self.sessions.get_mut(id) else { return Ok(()) };
        match method {
            "serverRequest/resolved" => self.settle(&p["requestId"].to_string()).await?,
            "thread/status/changed" if s.attached => {
                s.info.state.waiting_for = array(&p["status"]["activeFlags"]).first().and_then(string);
                self.state(id).await?;
            }
            "thread/tokenUsage/updated" => {
                let usage = &p["tokenUsage"];
                if let Some(window) = usage["modelContextWindow"].as_u64() {
                    self.send(HostFrame::Context {
                        session: id.into(),
                        tokens: usage["last"]["totalTokens"].as_u64(),
                        window,
                        parts: None,
                        compact_at: None,
                    })
                    .await?;
                }
            }
            "thread/settings/updated" => {
                let settings = &p["threadSettings"];
                s.settings().model = string(&settings["model"]);
                s.settings().effort = string(&settings["effort"]);
                if s.mode.is_none() {
                    s.sandbox(&settings["sandboxPolicy"]);
                }
                self.state(id).await?;
            }
            "turn/started" => {
                s.turn = string(&p["turn"]["id"]);
                s.info.state.busy = true;
                s.info.state.busy_since_ms = Some(now_ms());
                self.state(id).await?;
            }
            "item/fileChange/patchUpdated" => {
                if let Some(key) = string(&p["itemId"]) {
                    self.files.insert((id.into(), key), json!({"type":"fileChange","changes":p["changes"]}));
                }
            }
            "item/started" | "item/completed" => {
                let complete = method == "item/completed";
                let item = &p["item"];
                if item["type"] == "fileChange"
                    && let Some(key) = string(&item["id"])
                {
                    if complete {
                        self.files.remove(&(id.into(), key));
                    } else {
                        self.files.insert((id.into(), key), item.clone());
                    }
                }
                if let Some(log) = &mut s.log {
                    let before = log.records.len();
                    log.item(p["turnId"].as_str().unwrap_or_default(), item, complete, Some(now_ms()));
                    if log.records.len() > before {
                        self.broadcast(id, before).await?;
                    }
                }
            }
            "turn/completed" => self.ended(id, &p["turn"]).await?,
            "thread/closed" => {
                s.attached = false;
                s.loaded = false;
                s.turn = None;
                s.info.state.busy = false;
                s.info.state.busy_since_ms = None;
                s.info.state.compacting_since_ms = None;
                if !s.queue.is_empty() {
                    s.queue.clear();
                    self.hosted.queue_failed(id, "Codex queue: thread closed".into());
                }
                if let Some(request) = s.compact_request.take() {
                    self.send(HostFrame::Reply { id: request, error: Some("Codex thread closed".into()), value: None })
                        .await?;
                }
                self.files.retain(|(session, _), _| session != id);
                let stale: Vec<_> =
                    self.pending.iter().filter(|(_, p)| p.session == id).map(|(key, _)| key.clone()).collect();
                for key in stale {
                    self.settle(&key).await?;
                }
                self.state(id).await?;
            }
            _ => {}
        }
        Ok(())
    }

    async fn settle(&mut self, key: &str) -> Result<()> {
        if let Some(p) = self.pending.remove(key) {
            self.send(HostFrame::Settled { session: p.session, id: key.into() }).await?;
        }
        Ok(())
    }

    async fn ended(&mut self, id: &str, turn: &Value) -> Result<()> {
        let stale: Vec<_> = self
            .pending
            .iter()
            .filter(|(_, p)| p.session == id && turn["id"] == p.turn)
            .map(|(key, _)| key.clone())
            .collect();
        for key in stale {
            self.settle(&key).await?;
        }
        self.files.retain(|(session, _), _| session != id);
        let s = self.sessions.get_mut(id).unwrap();
        if let Some(log) = &mut s.log {
            let before = log.records.len();
            log.turn(turn);
            self.broadcast(id, before).await?;
        }
        let s = self.sessions.get_mut(id).unwrap();
        if s.turn.as_ref().is_some_and(|t| turn["id"] != *t) {
            return Ok(());
        }
        s.turn = None;
        s.info.state.busy = false;
        s.info.state.waiting_for = None;
        s.info.state.busy_since_ms = None;
        s.info.state.compacting_since_ms = None;
        s.info.last_error = (turn["status"] == "failed").then(|| "codex".into());
        s.info.updated_at_ms = now_ms();
        let compact = s.compact_request.take();
        let next = s.queue.pop_front();
        let sessions = vec![s.info.clone()];
        self.send(HostFrame::Sessions { sessions, removed: vec![], full: false }).await?;
        if let Some(request) = compact {
            let error = (turn["status"] != "completed")
                .then(|| string(&turn["error"]["message"]).unwrap_or_else(|| "Codex compaction interrupted".into()));
            self.send(HostFrame::Reply { id: request, error, value: None }).await?;
        }
        if let Some((message, text)) = next {
            if let Err(e) = self.start(id, &message, &text, None).await {
                // Later messages may depend on this one. Never run them after an
                // unrelated turn or retry a turn whose acknowledgement was lost.
                self.sessions.get_mut(id).unwrap().queue.clear();
                self.hosted.queue_failed(id, format!("Codex queue: {e:#}"));
                self.release(id).await;
            }
        } else {
            self.release(id).await;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests;
