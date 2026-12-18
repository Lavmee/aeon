//! Accepts iroh connections and serves the `aeon/0` protocol.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use aeon_proto::host::QueueAction;
use aeon_proto::{
    DesktopAction, DesktopPresence, FrameReader, HeldMessage, ImageSource, MessageHit, Request, Response, SessionInfo,
    SubscribeInput, write_frame,
};
use anyhow::{Context, Result, bail};
use iroh::endpoint::{Connection, RecvStream, SendStream};
use iroh::{Endpoint, EndpointId};
use serde_json::Value;
use tokio::sync::broadcast::error::RecvError;

use crate::agents;
use crate::agents::hosted::FollowEvent;
use crate::changes::Changes;
use crate::commands::Commands;
use crate::desktop::{ContextUsage, Desktop, DesktopEvent, PermissionAsk, WatchGuard};
use crate::images;
use crate::index::Index;
use crate::limits::Limits;
use crate::models::Models;
use crate::push::Pusher;
use crate::run::{self, PERMISSION_MODES, RunSpec};
use crate::sessions::{self, Batch, Form, Tail};
use crate::shape::Base;
use crate::sidebar::Sidebar;
use crate::store::{Store, now_ms};
use crate::uploads;

/// How often a follower looks at its file anyway, in case a file event went missing.
const FALLBACK: Duration = Duration::from_secs(3);
/// Lines read and sent at a time.
const BATCH: u64 = 256;
/// A burst of writes is one change for a list.
const SETTLE: Duration = Duration::from_millis(250);

pub struct Daemon {
    pub store: Store,
    pub projects_dir: PathBuf,
    pub claude_bin: Option<PathBuf>,
    pub host_name: String,
    pub allow_bypass: bool,
    pub policy: Arc<agents::Policy>,
    /// Sessions this daemon is running Claude in right now.
    pub running: Mutex<HashMap<String, RunInfo>>,
    /// Open connections per device, so status can show them and revoking can drop them.
    pub connections: Mutex<HashMap<EndpointId, Vec<(u64, Connection)>>>,
    pub next_conn_id: AtomicU64,
    /// Sessions open in Claude Code on this Mac, reached through the mod.
    pub desktop: Arc<Desktop>,
    /// Sessions of agents served by a host of their own (DeepSeek Harness), through its plugin.
    pub hosted: Arc<crate::agents::hosted::Hosted>,
    /// What is known of each transcript, so that none is read twice.
    pub index: Arc<Index>,
    /// Transcripts written, runs started or ended.
    pub changes: Changes,
    /// What the desktop app's sidebar pins.
    pub sidebar: Arc<Sidebar>,
    /// The subscription's limits as Claude last saw them.
    pub limits: Arc<Limits>,
    /// The slash commands Claude Code last listed in each folder.
    pub commands: Arc<Commands>,
    /// The models Claude Code last listed for its picker.
    pub models: Arc<Models>,
    /// Claude Code's memory, skills, mods and settings, for a phone to carry to another machine.
    pub claude_files: Arc<crate::claude_files::ClaudeFiles>,
    /// Phones' messages to this daemon's runs that wait for the turn to end.
    pub held: Arc<crate::held::Held>,
    /// Sends push notifications to phones; none when it couldn't be set up.
    pub pusher: Option<Arc<Pusher>>,
    /// Turns that ended in runs of this daemon's, and what Claude asks there while no phone
    /// follows: for pushes.
    pub news: tokio::sync::broadcast::Sender<run::RunNews>,
    /// This Mac's address, which a push names for the phone to know which Mac it came from.
    pub endpoint_id: String,
}

#[derive(Clone, Debug)]
pub struct RunInfo {
    pub cwd: PathBuf,
    /// The device whose stream follows the run.
    pub peer: EndpointId,
    pub started_at_ms: u64,
    /// Where a stream that takes the run over (`AttachRun`), and other clients' input
    /// (`RunInput`), go.
    pub controls: tokio::sync::mpsc::UnboundedSender<run::Control>,
    /// What Claude waits on in the run.
    pub asks: run::Asks,
}

impl Daemon {
    /// Closes connections from devices that are no longer paired.
    pub fn drop_revoked(&self) {
        if self.store.pairing_open() {
            return;
        }
        let mut conns = self.connections.lock().unwrap();
        conns.retain(|peer, list| {
            let keep = self.store.is_paired(peer).unwrap_or(true);
            if !keep {
                tracing::info!(peer = %peer.fmt_short(), "device revoked, closing");
                for (_, c) in list.iter() {
                    c.close(2u32.into(), b"revoked");
                }
            }
            keep
        });
    }
}

pub async fn serve(daemon: Arc<Daemon>, endpoint: Endpoint) {
    while let Some(incoming) = endpoint.accept().await {
        let daemon = daemon.clone();
        tokio::spawn(async move {
            let conn = match incoming.await {
                Ok(conn) => conn,
                Err(e) => return tracing::debug!("handshake failed: {e:#}"),
            };
            let peer = conn.remote_id();
            let paired = daemon.store.is_paired(&peer).unwrap_or(false);
            // Strangers may only connect while a pairing token is outstanding.
            if !paired && !daemon.store.pairing_open() {
                tracing::info!(peer = %peer.fmt_short(), "rejected unpaired device");
                conn.close(1u32.into(), b"not paired");
                return;
            }
            tracing::info!(peer = %peer.fmt_short(), paired, "connected");
            let conn_id = daemon.next_conn_id.fetch_add(1, Ordering::Relaxed);
            daemon.connections.lock().unwrap().entry(peer).or_default().push((conn_id, conn.clone()));
            handle_connection(daemon.clone(), conn, peer).await;
            {
                let mut conns = daemon.connections.lock().unwrap();
                if let Some(list) = conns.get_mut(&peer) {
                    list.retain(|(id, _)| *id != conn_id);
                    if list.is_empty() {
                        conns.remove(&peer);
                    }
                }
            }
            tracing::info!(peer = %peer.fmt_short(), "disconnected");
        });
    }
}

async fn handle_connection(daemon: Arc<Daemon>, conn: Connection, peer: EndpointId) {
    while let Ok((send, recv)) = conn.accept_bi().await {
        let daemon = daemon.clone();
        tokio::spawn(async move {
            if let Err(e) = handle_stream(&daemon, peer, send, recv).await {
                tracing::debug!(peer = %peer.fmt_short(), "stream ended: {e:#}");
            }
        });
    }
}

async fn handle_stream(daemon: &Daemon, peer: EndpointId, mut send: SendStream, recv: RecvStream) -> Result<()> {
    let mut reader = FrameReader::new(recv);
    let Some(request) = reader.next::<Request>().await? else { return Ok(()) };
    let kind = request_kind(&request);
    tracing::info!(peer = %peer.fmt_short(), request = kind, "request");

    let outcome = dispatch(daemon, peer, request, &mut reader, &mut send).await;
    if let Err(e) = &outcome {
        tracing::info!(peer = %peer.fmt_short(), request = kind, "failed: {e:#}");
        let _ = write_frame(&mut send, &Response::Error { message: format!("{e:#}") }).await;
    }
    let _ = send.finish();
    // Give the peer a moment to read the tail before the stream is dropped.
    let _ = tokio::time::timeout(Duration::from_secs(5), send.stopped()).await;
    Ok(())
}

async fn dispatch(
    daemon: &Daemon,
    peer: EndpointId,
    request: Request,
    reader: &mut FrameReader<RecvStream>,
    send: &mut SendStream,
) -> Result<()> {
    let paired = daemon.store.is_paired(&peer)?;
    match request {
        Request::Hello => {
            let reply = Response::Hello {
                daemon_version: env!("CARGO_PKG_VERSION").to_string(),
                host_name: daemon.host_name.clone(),
                paired,
            };
            write_frame(send, &reply).await
        }
        Request::Pair { token, device_name, kind } => {
            daemon.store.complete_pairing(&token, &peer, &device_name, kind.as_deref())?;
            tracing::info!(peer = %peer.fmt_short(), %device_name, "paired new device");
            write_frame(send, &Response::Paired { host_name: daemon.host_name.clone() }).await
        }
        _ if !paired => bail!("this device is not paired; scan the QR code from `aeond pair`"),
        Request::ListSessions { limit, before_ms } => {
            let (sessions, more) = list_page(daemon, limit, before_ms).await?;
            write_frame(send, &Response::Sessions { sessions, more }).await
        }
        Request::WatchSessions { limit, decisions } => {
            watch_sessions(daemon, limit, decisions == Some(true), reader, send).await
        }
        Request::Subscribe { session_id, from_line, tail, watch, timeline } if daemon.hosted.knows(&session_id) => {
            needs_timeline(daemon, &session_id, timeline)?;
            subscribe_hosted(daemon, &session_id, from_line, tail, watch.unwrap_or(true), reader, send).await
        }
        Request::Subscribe { session_id, from_line, tail, watch, timeline } => {
            check_disabled_hosted(daemon, &session_id)?;
            ensure_claude_enabled(daemon)?;
            let path = sessions::find_session_file(&daemon.projects_dir, &session_id)?;
            let index = daemon.index.clone();
            let p = path.clone();
            let (offset, line) = tokio::task::spawn_blocking(move || -> Result<(u64, u64)> {
                let line = backlog_start(from_line, tail, index.locate(&p, u64::MAX)?.1);
                let (offset, count) = index.locate(&p, line)?;
                Ok((offset, line.min(count)))
            })
            .await??;
            let watch = watch.unwrap_or(true);
            let form = form(timeline);
            subscribe(daemon, &session_id, &path, offset, line, form, watch, reader, send).await
        }
        Request::History { session_id, before_line, limit, timeline } if daemon.hosted.knows(&session_id) => {
            needs_timeline(daemon, &session_id, timeline)?;
            let page = daemon.hosted.history(&session_id, before_line, limit.clamp(1, 2000)).await?;
            for record in page.records {
                write_frame(send, &Response::Record(record)).await?;
            }
            write_frame(send, &Response::HistoryEnd { from_line: page.from_line }).await
        }
        Request::History { session_id, before_line, limit, timeline } => {
            check_disabled_hosted(daemon, &session_id)?;
            ensure_claude_enabled(daemon)?;
            let path = sessions::find_session_file(&daemon.projects_dir, &session_id)?;
            let from_line = before_line.saturating_sub(limit.clamp(1, 2000));
            let index = daemon.index.clone();
            let form = form(timeline);
            let batch = tokio::task::spawn_blocking(move || -> Result<Batch> {
                let (offset, count) = index.locate(&path, from_line)?;
                let mut tail = Tail::open_at(&path, offset, from_line.min(count), form)?;
                tail.read_available(before_line.min(count).saturating_sub(from_line))
            })
            .await??;
            send.write_all(&batch.frames).await?;
            write_frame(send, &Response::HistoryEnd { from_line }).await
        }
        Request::Upload { name, data } => {
            let home = daemon.store.home().to_path_buf();
            // Decoding megabytes is work for a blocking thread, not the runtime's.
            let path = tokio::task::spawn_blocking(move || {
                let bytes = data_encoding::BASE64.decode(data.as_bytes()).context("the file is not base64")?;
                uploads::save(&home, &name, &bytes)
            })
            .await??;
            tracing::info!(peer = %peer.fmt_short(), path = %path.display(), "file uploaded");
            write_frame(send, &Response::Uploaded { path: path.display().to_string() }).await
        }
        Request::Desktop { session_id, action }
            if daemon.hosted.knows(&session_id) && !matches!(action, DesktopAction::Decide { .. }) =>
        {
            daemon.hosted.act(&session_id, action).await?;
            write_frame(send, &Response::Done).await
        }
        Request::Desktop { session_id, action } => {
            check_disabled_hosted(daemon, &session_id)?;
            if !daemon.hosted.knows(&session_id) {
                ensure_claude_enabled(daemon)?;
            }
            daemon.desktop.act(&session_id, action)?;
            write_frame(send, &Response::Done).await
        }
        Request::Pin { session_id, pinned, position } if daemon.hosted.knows(&session_id) => {
            daemon.hosted.pin(session_id, pinned, position).await?;
            write_frame(send, &Response::Done).await
        }
        Request::Pin { position: Some(_), .. } => bail!("Only pinned Codex chats can be moved"),
        Request::Pin { session_id, pinned, position: None } => {
            check_disabled_hosted(daemon, &session_id)?;
            ensure_claude_enabled(daemon)?;
            let sidebar = daemon.sidebar.clone();
            let id = session_id.clone();
            let app_id = tokio::task::spawn_blocking(move || sidebar.shown().rows.remove(&id))
                .await?
                .context("This session isn't in the sidebar of Claude on the Mac")?;
            daemon.desktop.pin(&session_id, &app_id, pinned).await?;
            tracing::info!(peer = %peer.fmt_short(), session = %session_id, pinned, "sidebar pin set");
            write_frame(send, &Response::Done).await
        }
        Request::ListAgents => {
            let mut agents = if daemon.policy.enabled(agents::claude::ID) { agents::list() } else { Vec::new() };
            agents.extend(daemon.hosted.agents());
            write_frame(send, &Response::Agents { agents }).await
        }
        Request::ListFolders { path } => {
            let (path, folders) = tokio::task::spawn_blocking(move || crate::folders::list(path)).await??;
            write_frame(send, &Response::Folders { path, folders }).await
        }
        Request::ListCommands { cwd, agent } => {
            let commands = match agent.as_deref() {
                agent if agents::is_claude(agent) => {
                    if daemon.policy.enabled(agents::claude::ID) {
                        daemon.commands.for_phone(&cwd)
                    } else {
                        Vec::new()
                    }
                }
                Some(agent) => daemon.hosted.commands(agent, &cwd).unwrap_or_default(),
                None => Vec::new(),
            };
            write_frame(send, &Response::Commands { commands }).await
        }
        Request::ListModels { agent } => {
            let models = match agent.as_deref() {
                agent if agents::is_claude(agent) => {
                    if daemon.policy.enabled(agents::claude::ID)
                        && let Some(claude_bin) = &daemon.claude_bin
                    {
                        daemon.models.for_phone(claude_bin, daemon.store.home()).await
                    } else {
                        Vec::new()
                    }
                }
                Some(agent) => daemon.hosted.models(agent).unwrap_or_default(),
                None => Vec::new(),
            };
            write_frame(send, &Response::Models { models }).await
        }
        Request::WithdrawMessage { session_id, id } if daemon.hosted.knows(&session_id) => {
            daemon.hosted.queue(&session_id, &id, QueueAction::Remove).await?;
            write_frame(send, &Response::Done).await
        }
        Request::EditMessage { session_id, id, text } if daemon.hosted.knows(&session_id) => {
            if text.trim().is_empty() {
                bail!("empty message");
            }
            daemon.hosted.queue(&session_id, &id, QueueAction::Edit { text }).await?;
            write_frame(send, &Response::Done).await
        }
        Request::SendMessageNow { session_id, id } if daemon.hosted.knows(&session_id) => {
            daemon.hosted.queue(&session_id, &id, QueueAction::Steer).await?;
            write_frame(send, &Response::Done).await
        }
        Request::WithdrawMessage { session_id, id } => {
            check_disabled_hosted(daemon, &session_id)?;
            ensure_claude_enabled(daemon)?;
            if daemon.desktop.withdraw(&session_id, &id) || daemon.held.withdraw(&session_id, &id) {
                tracing::info!(session = %session_id, "message taken back before Claude read it");
                write_frame(send, &Response::Done).await
            } else {
                bail!("Claude already has this message")
            }
        }
        Request::EditMessage { session_id, id, text } => {
            check_disabled_hosted(daemon, &session_id)?;
            ensure_claude_enabled(daemon)?;
            if text.trim().is_empty() {
                bail!("empty message");
            }
            if daemon.desktop.edit(&session_id, &id, &text) || daemon.held.edit(&session_id, &id, &text) {
                write_frame(send, &Response::Done).await
            } else {
                bail!("Claude already has this message")
            }
        }
        Request::SendMessageNow { session_id, id } => {
            check_disabled_hosted(daemon, &session_id)?;
            ensure_claude_enabled(daemon)?;
            if daemon.desktop.send_now(&session_id, &id)? {
                tracing::info!(session = %session_id, "message sent into the turn under way");
                write_frame(send, &Response::Done).await
            } else if daemon.held.contains(&session_id, &id) {
                bail!("This session takes messages only between turns")
            } else {
                bail!("Claude already has this message")
            }
        }
        Request::ClaudeInventory => {
            ensure_claude_enabled(daemon)?;
            let files = daemon.claude_files.clone();
            let inventory = tokio::task::spawn_blocking(move || files.inventory()).await?;
            write_frame(send, &Response::ClaudeInventory { inventory }).await
        }
        Request::ClaudeRead { paths } => {
            ensure_claude_enabled(daemon)?;
            let files = daemon.claude_files.clone();
            let files = tokio::task::spawn_blocking(move || files.read(&paths)).await??;
            write_frame(send, &Response::ClaudeFiles { files }).await
        }
        Request::ClaudeWrite { files, settings, plugins } => {
            ensure_claude_enabled(daemon)?;
            let claude_files = daemon.claude_files.clone();
            let written = tokio::task::spawn_blocking(move || claude_files.write(&files, &settings)).await??;
            let plugins = match &daemon.claude_bin {
                Some(bin) => crate::claude_files::install(bin, &plugins).await,
                None => Vec::new(),
            };
            tracing::info!(peer = %peer.fmt_short(), written, plugins = plugins.len(), "claude files written");
            write_frame(send, &Response::ClaudeWritten { written, plugins }).await
        }
        Request::Image { source: ImageSource::Line { session_id, line, index } }
            if daemon.hosted.knows(&session_id) =>
        {
            let picture = daemon.hosted.image(&session_id, line, index).await?;
            write_frame(send, &Response::Image { media_type: picture.media_type, data: picture.data }).await
        }
        Request::Image { source } => {
            if let ImageSource::Line { session_id, .. } = &source {
                check_disabled_hosted(daemon, session_id)?;
                ensure_claude_enabled(daemon)?;
            }
            let index = daemon.index.clone();
            let projects_dir = daemon.projects_dir.clone();
            let uploads = uploads::dir(daemon.store.home());
            // A line with pictures is megabytes to read and parse: a blocking thread's work.
            let picture = tokio::task::spawn_blocking(move || match source {
                ImageSource::Line { session_id, line, index: picture } => {
                    let path = sessions::find_session_file(&projects_dir, &session_id)?;
                    images::of_line(&index, &path, line, picture)
                }
                ImageSource::Upload { path } => images::uploaded(&uploads, &path),
            })
            .await??;
            write_frame(send, &Response::Image { media_type: picture.media_type, data: picture.data }).await
        }
        Request::TestPush => {
            let pusher = daemon.pusher.as_ref().context("push notifications could not be set up on this Mac")?;
            pusher.test(daemon, &peer.to_string()).await?;
            write_frame(send, &Response::Done).await
        }
        Request::DecisionRoute { set } => {
            if let Some(route) = set {
                daemon.store.set_decision_route(route)?;
                daemon.desktop.set_route(route);
            }
            write_frame(send, &Response::DecisionRoute { route: daemon.desktop.route() }).await
        }
        Request::Update { mode, check, install } => {
            let update = crate::update::request(daemon.store.home(), mode, check, install).await?;
            write_frame(send, &Response::Update { update }).await
        }
        Request::SetPush { target } => {
            if let Some(target) = &target {
                crate::push::check_target(target)?;
            }
            let via = match &target {
                None => "off",
                Some(t) if t.relay.is_some() => "relay",
                Some(_) => "apns",
            };
            daemon.store.set_push(&peer, target)?;
            tracing::info!(peer = %peer.fmt_short(), via, "push notifications set");
            write_frame(send, &Response::Done).await
        }
        Request::Run { session_id, cwd, prompt, permission_mode, model, thinking, effort, fast, rejoins, events } => {
            if let Some(id) = &session_id {
                check_disabled_hosted(daemon, id)?;
            }
            ensure_claude_enabled(daemon)?;
            let claude_bin =
                daemon.claude_bin.clone().context("can't find the `claude` executable; pass --claude-bin")?;
            if let Some(mode) = &permission_mode {
                if !PERMISSION_MODES.contains(&mode.as_str()) {
                    bail!("unknown permission mode {mode}");
                }
                if mode == "bypassPermissions" && !daemon.allow_bypass {
                    bail!("bypassPermissions is disabled (start the daemon with --allow-bypass)");
                }
            }
            if let Some(model) = &model {
                run::validate_model(model)?;
            }
            if let Some(effort) = &effort
                && !run::EFFORT_LEVELS.contains(&effort.as_str())
            {
                bail!("unknown effort level {effort}");
            }
            if prompt.trim().is_empty() {
                bail!("empty prompt");
            }
            let (session_id, cwd, new_session) = match session_id {
                Some(id) if daemon.hosted.knows(&id) => {
                    let agent = daemon.hosted.agent_of(&id).unwrap_or_default();
                    bail!(
                        "this session is open in {} on the Mac; send the message there instead",
                        daemon.hosted.name(&agent)
                    )
                }
                Some(id) => {
                    // A second Claude in a session open at the Mac would fork its history.
                    if daemon.desktop.presence(&id).is_some() {
                        bail!("this session is open in Claude on the Mac; send the message there instead");
                    }
                    let path = sessions::find_session_file(&daemon.projects_dir, &id)?;
                    let cwd = tokio::task::spawn_blocking(move || sessions::cwd_of(&path)).await??;
                    (id, cwd, false)
                }
                None => {
                    let cwd = PathBuf::from(cwd.context("cwd is required for a new session")?);
                    (new_uuid()?, cwd, true)
                }
            };
            if !cwd.is_absolute() || !cwd.is_dir() {
                bail!("working directory {} does not exist", cwd.display());
            }
            let (controls, controlled) = tokio::sync::mpsc::unbounded_channel();
            let asks = run::Asks::default();
            let info = RunInfo { cwd: cwd.clone(), peer, started_at_ms: now_ms(), controls, asks: asks.clone() };
            let guard = RunningGuard::claim(daemon, &session_id, info)?;
            let started =
                new_session.then(|| (daemon.sidebar.clone(), daemon.projects_dir.clone(), session_id.clone()));
            let spec = RunSpec {
                claude_bin,
                cwd,
                read_dirs: vec![uploads::dir(daemon.store.home())],
                limits: daemon.limits.clone(),
                commands: daemon.commands.clone(),
                models: daemon.models.clone(),
                news: daemon.news.clone(),
                session_id,
                new_session,
                prompt,
                permission_mode,
                model,
                thinking,
                effort,
                fast: fast == Some(true),
                rejoins: rejoins == Some(true),
                held: daemon.held.clone(),
                transcripts: Some((daemon.projects_dir.clone(), daemon.index.clone())),
                asks,
            };
            // The run goes on when this stream is lost, until Claude exits: it is no longer
            // running then, whatever became of the stream.
            let (client, stream) = run::client(events == Some(true));
            let claude = async move {
                let outcome = run::run(spec, client, controlled).await;
                drop(guard);
                if let Some((sidebar, projects_dir, session)) = started {
                    tokio::spawn(async move {
                        // A run that failed before Claude wrote anything left no session to show.
                        let id = session.clone();
                        let written = tokio::task::spawn_blocking(move || {
                            sessions::find_session_file(&projects_dir, &id).is_ok()
                        });
                        if written.await.unwrap_or(false) {
                            sidebar.take_in(&session).await;
                        }
                    });
                }
                outcome
            };
            let (outcome, ()) = tokio::join!(claude, run::follow(stream, reader, send));
            outcome
        }
        Request::Start { agent, cwd, text, id, mode, model, effort } => {
            if text.trim().is_empty() {
                bail!("empty prompt");
            }
            if !Path::new(&cwd).is_absolute() || !Path::new(&cwd).is_dir() {
                bail!("working directory {cwd} does not exist");
            }
            let message = id.unwrap_or_else(|| format!("aeon-{}", now_ms()));
            let session_id = daemon.hosted.create(&agent, cwd, message, text, mode, model, effort).await?;
            tracing::info!(peer = %peer.fmt_short(), %agent, session = %session_id, "session started");
            write_frame(send, &Response::Started { session_id }).await
        }
        Request::AttachRun { session_id, events } => {
            let (client, stream) = run::client(events == Some(true));
            let found = daemon.running.lock().unwrap().get_mut(&session_id).is_some_and(|info| {
                info.peer = peer;
                info.controls.send(run::Control::Join(client)).is_ok()
            });
            if found {
                tracing::info!(peer = %peer.fmt_short(), session = %session_id, "run taken over");
                // The run says first where it is: in a turn, or waiting between turns.
                run::follow(stream, reader, send).await;
                Ok(())
            } else {
                write_frame(send, &Response::RunFinished { session_id: Some(session_id), exit_code: None }).await
            }
        }
        Request::Search { query, limit, before_ms, session_id } => {
            search(daemon, query, limit, before_ms, session_id, reader, send).await
        }
        Request::Reply { session_id, request_id, reply } => {
            if daemon.desktop.holds(&session_id, &request_id) {
                daemon.desktop.reply(&session_id, &request_id, reply)?;
                return write_frame(send, &Response::Done).await;
            }
            let (done, taken) = tokio::sync::oneshot::channel();
            let sent = daemon
                .running
                .lock()
                .unwrap()
                .get(&session_id)
                .is_some_and(|info| info.controls.send(run::Control::Reply(request_id, reply, done)).is_ok());
            if !sent {
                bail!("this permission request is no longer waiting");
            }
            match taken.await {
                Ok(Ok(())) => write_frame(send, &Response::Done).await,
                Ok(Err(why)) => bail!("{why}"),
                Err(_) => bail!("Claude has finished in this session"),
            }
        }
        Request::RunInput { session_id, input } => {
            let (reply, taken) = tokio::sync::oneshot::channel();
            let sent = daemon
                .running
                .lock()
                .unwrap()
                .get(&session_id)
                .is_some_and(|info| info.controls.send(run::Control::Input(input, reply)).is_ok());
            if !sent {
                bail!("Claude isn't running in this session");
            }
            match taken.await {
                Ok(Ok(())) => write_frame(send, &Response::Done).await,
                Ok(Err(why)) => bail!("{why}"),
                Err(_) => bail!("Claude has finished in this session"),
            }
        }
    }
}

/// Sends the backlog, then follows the file until the client closes its side.
/// Meanwhile, unless it says otherwise (`watch`, then `SubscribeInput::Watch`), the client
/// counts as watching the session: permission requests of a session open at the Mac come
/// to clients then. They come here with the session's state either way. What Claude's
/// requests carry besides the conversation comes after the backlog, which may begin past
/// where the transcript last recorded it, and again whenever a new record streams by.
#[allow(clippy::too_many_arguments)]
async fn subscribe(
    daemon: &Daemon,
    session_id: &str,
    path: &Path,
    offset: u64,
    first_line: u64,
    form: Form,
    watch: bool,
    reader: &mut FrameReader<RecvStream>,
    send: &mut SendStream,
) -> Result<()> {
    // Listen first, so nothing between the catch-up and the live part is missed.
    let mut events = daemon.desktop.events();
    let mut changes = daemon.changes.subscribe();
    let mut watching = watch.then(|| daemon.desktop.watch(session_id));
    let mut tail = Some(Tail::open_at(path, offset, first_line, form)?);
    loop {
        let batch = read(&mut tail, BATCH).await?;
        send.write_all(&batch.frames).await?;
        if batch.lines < BATCH {
            break;
        }
    }
    let next_line = tail.as_ref().map_or(first_line, Tail::next_line);
    write_frame(send, &Response::CaughtUp { next_line, first_line: Some(first_line) }).await?;
    let mut base = context_base(daemon, path).await;
    if let Some(base) = base {
        write_frame(send, &base_frame(base)).await?;
    }
    where_it_stands(daemon, session_id, send).await?;

    let mut fallback = tokio::time::interval(FALLBACK);
    fallback.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        let look = tokio::select! {
            changed = changes.changed() => changed.is_ok(),
            _ = fallback.tick() => true,
            frame = reader.next::<Value>() => {
                let Ok(Some(frame)) = frame else { return Ok(()) };
                toggle_watch(daemon, session_id, &mut watching, frame);
                false
            }
            event = events.recv() => {
                match event {
                    Ok(event) if event.session() == session_id => write_frame(send, &desktop_frame(daemon, &event)).await?,
                    Ok(_) => {}
                    // Too far behind: say where things stand now.
                    Err(RecvError::Lagged(_)) => where_it_stands(daemon, session_id, send).await?,
                    Err(RecvError::Closed) => return Ok(()),
                }
                false
            }
        };
        if look {
            let batch = read(&mut tail, u64::MAX).await?;
            send.write_all(&batch.frames).await?;
            if batch.shape {
                let now = context_base(daemon, path).await;
                if let Some(now) = now
                    && base != Some(now)
                {
                    write_frame(send, &base_frame(now)).await?;
                    base = Some(now);
                }
            }
        }
    }
}

/// Follows a session of an agent's host as `subscribe` follows a transcript: the backlog, then
/// what the session is doing and waits on, then each new record. When the host goes, the session
/// shows as closed, and it is followed again from where it was once the host is back.
#[allow(clippy::too_many_arguments)]
async fn subscribe_hosted(
    daemon: &Daemon,
    session_id: &str,
    from_line: Option<u64>,
    tail: Option<u64>,
    watch: bool,
    reader: &mut FrameReader<RecvStream>,
    send: &mut SendStream,
) -> Result<()> {
    // Listen first, so nothing between the catch-up and the live part is missed.
    let mut events = daemon.desktop.events();
    let mut hosts = daemon.hosted.changes();
    let mut watching = watch.then(|| daemon.desktop.watch(session_id));
    // Opening the agent's app takes seconds with nothing else to show meanwhile.
    if let Some(agent) = daemon.hosted.starts(session_id) {
        write_frame(send, &Response::AgentStarting { agent }).await?;
    }
    let mut follow = Some(daemon.hosted.follow(session_id, from_line, tail).await?);
    let (first_line, mut next_line) = follow.as_ref().map(|f| (f.followed.first_line, f.followed.next_line)).unwrap();
    // The backlog came before the follow's reply; what came after it is live already.
    let mut live = Vec::new();
    while let Some(event) = follow.as_mut().and_then(|f| f.events.try_recv().ok()) {
        match event {
            FollowEvent::Records(records) => {
                for record in records {
                    if record.line < next_line {
                        write_frame(send, &Response::Record(record)).await?;
                    } else {
                        live.push(FollowEvent::Records(vec![record]));
                    }
                }
            }
            ended => live.push(ended),
        }
    }
    write_frame(send, &Response::CaughtUp { next_line, first_line: Some(first_line) }).await?;
    where_it_stands(daemon, session_id, send).await?;
    let mut live = live.into_iter();
    loop {
        let event = match live.next() {
            Some(event) => Some(event),
            None => tokio::select! {
                event = async {
                    match follow.as_mut() {
                        Some(f) => f.events.recv().await,
                        None => std::future::pending().await,
                    }
                } => Some(event.unwrap_or(FollowEvent::Ended(None))),
                changed = hosts.changed() => {
                    if changed.is_err() {
                        return Ok(());
                    }
                    if follow.is_none() && daemon.hosted.online(session_id) {
                        match daemon.hosted.follow(session_id, Some(next_line), None).await {
                            Ok(f) => follow = Some(f),
                            Err(e) => tracing::debug!(session = %session_id, "not followed again: {e:#}"),
                        }
                    }
                    None
                }
                frame = reader.next::<Value>() => {
                    let Ok(Some(frame)) = frame else { return Ok(()) };
                    toggle_watch(daemon, session_id, &mut watching, frame);
                    None
                }
                event = events.recv() => {
                    match event {
                        Ok(event) if event.session() == session_id => write_frame(send, &desktop_frame(daemon, &event)).await?,
                        Ok(_) => {}
                        Err(RecvError::Lagged(_)) => where_it_stands(daemon, session_id, send).await?,
                        Err(RecvError::Closed) => return Ok(()),
                    }
                    None
                }
            },
        };
        match event {
            Some(FollowEvent::Records(records)) => {
                // A follow taken up again starts where the host's window does: skip what was sent.
                for record in records {
                    if record.line < next_line {
                        continue;
                    }
                    next_line = record.line + 1;
                    write_frame(send, &Response::Record(record)).await?;
                }
            }
            Some(FollowEvent::Ended(None)) => follow = None,
            Some(FollowEvent::Ended(Some(error))) => bail!("{error}"),
            None => {}
        }
    }
}

/// A client's say on whether its stream watches the session (`SubscribeInput::Watch`); what
/// isn't one is a later client's, read and let be.
fn toggle_watch(daemon: &Daemon, session_id: &str, watching: &mut Option<WatchGuard>, frame: Value) {
    if let Ok(SubscribeInput::Watch { on }) = serde_json::from_value(frame)
        && on != watching.is_some()
    {
        match watching.take() {
            Some(guard) => guard.stop(),
            None => *watching = Some(daemon.desktop.watch(session_id)),
        }
    }
}

/// What a session open on the Mac is doing, how full its context is and what it waits on.
async fn where_it_stands(daemon: &Daemon, session_id: &str, send: &mut SendStream) -> Result<()> {
    write_frame(send, &desktop_state(daemon.desktop.presence(session_id), daemon.desktop.messages(session_id))).await?;
    if let Some(context) = daemon.desktop.context(session_id) {
        write_frame(send, &context_frame(context)).await?;
    }
    for ask in daemon.desktop.pending(session_id) {
        write_frame(send, &permission_request(&ask)).await?;
    }
    Ok(())
}

fn desktop_frame(daemon: &Daemon, event: &DesktopEvent) -> Response {
    match event {
        // The messages as they are now: what changed them may have come since.
        DesktopEvent::State { presence, session } => desktop_state(presence.clone(), daemon.desktop.messages(session)),
        DesktopEvent::Permission { ask, .. } => permission_request(ask),
        DesktopEvent::Resolved { request_id, .. } => Response::PermissionResolved { request_id: request_id.clone() },
        DesktopEvent::Context { context, .. } => context_frame(context.clone()),
        DesktopEvent::Compacted { error, .. } => Response::Compacted { error: error.clone() },
        DesktopEvent::Refused { error, .. } => Response::DesktopRefused { error: error.clone() },
    }
}

/// A session of another agent comes only as the timeline: a client from before it can't draw it.
fn needs_timeline(daemon: &Daemon, session_id: &str, timeline: Option<bool>) -> Result<()> {
    if timeline != Some(true) {
        let agent = daemon.hosted.agent_of(session_id).unwrap_or_default();
        bail!("Update Aeon on this device to open {} sessions", daemon.hosted.name(&agent));
    }
    Ok(())
}

/// The line a subscription's backlog begins at, in a transcript of `count` lines: `from_line`, or
/// `tail` lines before the end; with both, `from_line` unless it is further back than that. Lines
/// kept long ago would otherwise bring everything since, which a client shows only once it has it
/// all: minutes through a relay. A `from_line` past the end stays, so that `caught_up` tells the
/// client the transcript got shorter.
fn backlog_start(from_line: Option<u64>, tail: Option<u64>, count: u64) -> u64 {
    let end = tail.map(|tail| count.saturating_sub(tail));
    match (from_line, end) {
        (Some(from), Some(end)) => from.max(end),
        (Some(from), None) => from,
        (None, Some(end)) => end,
        (None, None) => 0,
    }
}

/// How a client asked for transcript lines.
fn form(timeline: Option<bool>) -> Form {
    if timeline == Some(true) { Form::Record } else { Form::Entry }
}

/// Reads on a blocking thread, the tail going there and back.
async fn read(tail: &mut Option<Tail>, max: u64) -> Result<Batch> {
    let mut t = tail.take().context("tail lost")?;
    let (t, batch) = tokio::task::spawn_blocking(move || {
        let batch = t.read_available(max);
        (t, batch)
    })
    .await?;
    *tail = Some(t);
    batch
}

/// A page of the session list, newest first, and whether older ones follow; what is running and
/// open on the Mac filled in.
async fn list_page(daemon: &Daemon, limit: Option<usize>, before_ms: Option<u64>) -> Result<(Vec<SessionInfo>, bool)> {
    let limit = limit.unwrap_or(50).clamp(1, 500);
    let (mut sessions, more) = if daemon.policy.enabled(agents::claude::ID) {
        let dir = daemon.projects_dir.clone();
        let index = daemon.index.clone();
        let sidebar = daemon.sidebar.clone();
        tokio::task::spawn_blocking(move || -> Result<(Vec<SessionInfo>, bool)> {
            let files = Index::files(&dir)?;
            index.retain(&files);
            let mut out = Vec::with_capacity(limit);
            let mut candidates = files.iter().filter(|f| before_ms.is_none_or(|b| f.modified_ms() < b)).peekable();
            while out.len() < limit {
                let Some(file) = candidates.next() else { break };
                match index.summary(file) {
                    Ok(Some(info)) => out.push(info),
                    Ok(None) => {}
                    Err(e) => tracing::debug!(path = %file.path.display(), "skipping session: {e:#}"),
                }
            }
            let shown = sidebar.shown();
            for info in &mut out {
                shown.mark(info);
            }
            Ok((out, candidates.peek().is_some()))
        })
        .await??
    } else {
        (Vec::new(), false)
    };
    // Other agents' sessions go in by when they changed. One that falls past the page comes on a
    // later one: the page's last session is where the next begins.
    let mut hosted: Vec<SessionInfo> =
        daemon.hosted.sessions().into_iter().filter(|s| before_ms.is_none_or(|b| s.updated_at_ms < b)).collect();
    let more = if hosted.is_empty() {
        more
    } else {
        sessions.append(&mut hosted);
        sessions.sort_by_key(|s| std::cmp::Reverse(s.updated_at_ms));
        let cut = sessions.len() > limit;
        sessions.truncate(limit);
        more || cut
    };
    fill_live(daemon, &mut sessions);
    Ok((sessions, more))
}

/// What a transcript doesn't say of its session: whether this daemon runs Claude there, whether
/// it is open on the Mac, and since when it works.
fn fill_live(daemon: &Daemon, sessions: &mut [SessionInfo]) {
    let desktop = daemon.desktop.presences();
    let busy_since = daemon.desktop.busy_since();
    let running = daemon.running.lock().unwrap();
    for s in sessions {
        let run = running.get(&s.id);
        s.running = run.is_some();
        s.desktop = desktop.get(&s.id).cloned();
        s.busy_since_ms = run.map(|r| r.started_at_ms).or_else(|| busy_since.get(&s.id).copied());
    }
}

/// Searches the transcripts on a blocking thread, a session's hits at a time, as fast as the
/// client reads them; the client closing its side stops it.
#[allow(clippy::too_many_arguments)]
async fn search(
    daemon: &Daemon,
    query: String,
    limit: Option<usize>,
    before_ms: Option<u64>,
    session_id: Option<String>,
    reader: &mut FrameReader<RecvStream>,
    send: &mut SendStream,
) -> Result<()> {
    let text = query;
    let query = crate::search::Query::new(&text)?;
    let bounds = crate::search::Bounds::new(limit, session_id.is_some());
    // Other agents' sessions come first, on the first page only: their hosts search them.
    let hosted_only = session_id.as_deref().is_some_and(|id| daemon.hosted.knows(id));
    if hosted_only || before_ms.is_none() {
        let hits = daemon.hosted.search(&text, session_id.as_deref(), bounds.limit).await;
        let mut by_session: HashMap<String, Vec<MessageHit>> = HashMap::new();
        for hit in hits.messages {
            by_session.entry(hit.session_id.clone()).or_default().push(hit);
        }
        let somewhere: std::collections::HashSet<String> = hits.sessions.into_iter().collect();
        let mut found: Vec<(SessionInfo, Vec<MessageHit>)> = daemon
            .hosted
            .sessions()
            .into_iter()
            .filter(|info| session_id.as_deref().is_none_or(|id| id == info.id))
            .filter_map(|info| {
                let messages = by_session.remove(&info.id).unwrap_or_default();
                let found = !messages.is_empty() || somewhere.contains(&info.id) || query.names(&info);
                found.then_some((info, messages))
            })
            .collect();
        found.sort_by_key(|(info, _)| std::cmp::Reverse(info.updated_at_ms));
        for (info, messages) in found {
            let mut sessions = vec![info];
            fill_live(daemon, &mut sessions);
            write_frame(send, &Response::SearchHits { sessions, messages }).await?;
        }
    }
    if hosted_only || !daemon.policy.enabled(agents::claude::ID) {
        return write_frame(send, &Response::SearchEnd { more: false, before_ms: None }).await;
    }
    let files = match &session_id {
        Some(id) => {
            let path = sessions::find_session_file(&daemon.projects_dir, id)?;
            let meta = std::fs::metadata(&path)?;
            vec![crate::index::FileStat { path, modified: meta.modified()?, len: meta.len() }]
        }
        None => {
            let dir = daemon.projects_dir.clone();
            let mut files = tokio::task::spawn_blocking(move || Index::files(&dir)).await??;
            files.retain(|f| before_ms.is_none_or(|b| f.modified_ms() < b));
            files
        }
    };
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    // Whatever ends this stream, the walk stops with it.
    struct Stop(Arc<std::sync::atomic::AtomicBool>);
    impl Drop for Stop {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Relaxed);
        }
    }
    let _stop = Stop(stop.clone());
    let (found, mut hits) = tokio::sync::mpsc::channel(16);
    let (index, sidebar) = (daemon.index.clone(), daemon.sidebar.clone());
    let walking = tokio::task::spawn_blocking(move || {
        let shown = sidebar.shown();
        crate::search::walk(&index, &files, &query, &bounds, &stop, |mut info, messages| {
            shown.mark(&mut info);
            found.blocking_send((info, messages)).is_ok()
        })
    });
    loop {
        tokio::select! {
            hit = hits.recv() => {
                let Some((info, messages)) = hit else { break };
                let mut sessions = vec![info];
                fill_live(daemon, &mut sessions);
                write_frame(send, &Response::SearchHits { sessions, messages }).await?;
            }
            frame = reader.next::<Value>() => {
                if !matches!(frame, Ok(Some(_))) {
                    return Ok(());
                }
            }
        }
    }
    let end = walking.await?;
    write_frame(send, &Response::SearchEnd { more: end.more, before_ms: end.before_ms }).await
}

/// The decisions waiting now, as news for a client told `sent` before; none when nothing changed.
async fn decisions_news(daemon: &Daemon, sent: &mut crate::decisions::Sent) -> Result<Option<Response>> {
    let asks = crate::decisions::waiting(daemon);
    let (projects, index) = (daemon.projects_dir.clone(), daemon.index.clone());
    let mut now = tokio::task::spawn_blocking(move || crate::decisions::named(&projects, &index, asks)).await?;
    for decision in &mut now {
        decision.agent = daemon.hosted.agent_of(&decision.session_id);
        if decision.title.is_none() && decision.agent.is_some() {
            decision.title = daemon.hosted.title(&decision.session_id);
        }
    }
    Ok(sent.news(now))
}

/// A phone pages from the oldest timestamp it has. When a pin changes further
/// down, send the intervening rows too so scrolling still reaches every chat.
async fn older_pins(daemon: &Daemon, sent: &mut HashMap<String, SessionInfo>, send: &mut SendStream) -> Result<()> {
    let mut pins = daemon.hosted.pin_changes(sent);
    let Some(through) = pins.iter().map(|s| s.updated_at_ms).min() else { return Ok(()) };
    let mut before = sent.values().map(|s| s.updated_at_ms).min();
    while let Some(cursor) = before.filter(|t| *t > through) {
        let (mut page, more) = list_page(daemon, Some(100), Some(cursor)).await?;
        before = page.last().map(|s| s.updated_at_ms);
        page.retain(|s| s.updated_at_ms >= through && sent.get(&s.id) != Some(s));
        if !page.is_empty() {
            sent.extend(page.iter().map(|s| (s.id.clone(), s.clone())));
            write_frame(send, &Response::SessionsChanged { sessions: page, removed: Vec::new() }).await?;
        }
        if !more {
            break;
        }
    }
    // A row already sent, or tied with a page boundary, is outside the pages above.
    pins.retain(|s| s.pinned != sent.get(&s.id).and_then(|old| old.pinned));
    if !pins.is_empty() {
        fill_live(daemon, &mut pins);
        sent.extend(pins.iter().map(|s| (s.id.clone(), s.clone())));
        write_frame(send, &Response::SessionsChanged { sessions: pins, removed: Vec::new() }).await?;
    }
    Ok(())
}

/// The newest sessions, then each one that changes, until the phone closes the stream; with
/// `decisions`, what Claude waits on in any session too.
async fn watch_sessions(
    daemon: &Daemon,
    limit: Option<usize>,
    decisions: bool,
    reader: &mut FrameReader<RecvStream>,
    send: &mut SendStream,
) -> Result<()> {
    let mut changes = daemon.changes.subscribe();
    let mut events = daemon.desktop.events();
    let mut limits = daemon.limits.subscribe();
    let mut runs = daemon.news.subscribe();
    let mut hosts = daemon.hosted.changes();
    let (sessions, more) = list_page(daemon, limit, None).await?;
    let mut sent: HashMap<String, SessionInfo> = sessions.iter().map(|s| (s.id.clone(), s.clone())).collect();
    write_frame(send, &Response::Sessions { sessions, more }).await?;
    let mut told = crate::decisions::Sent::default();
    if decisions && let Some(frame) = decisions_news(daemon, &mut told).await? {
        write_frame(send, &frame).await?;
    }
    let reading = limits.borrow_and_update().clone();
    if let Some(reading) = reading {
        write_frame(send, &Response::Limits { windows: reading.windows, observed_at_ms: reading.observed_at_ms })
            .await?;
    }
    if more {
        older_pins(daemon, &mut sent, send).await?;
    }
    loop {
        tokio::select! {
            changed = changes.changed() => if changed.is_err() { return Ok(()) },
            changed = hosts.changed() => if changed.is_err() { return Ok(()) },
            changed = limits.changed() => {
                if changed.is_err() {
                    return Ok(());
                }
                let reading = limits.borrow_and_update().clone();
                if let Some(reading) = reading {
                    write_frame(send, &Response::Limits { windows: reading.windows, observed_at_ms: reading.observed_at_ms }).await?;
                }
                continue;
            }
            event = events.recv() => match event {
                Ok(event) if matches!(*event, DesktopEvent::State { .. }) => {}
                Ok(event) if matches!(*event, DesktopEvent::Permission { .. } | DesktopEvent::Resolved { .. }) => {
                    if decisions && let Some(frame) = decisions_news(daemon, &mut told).await? {
                        write_frame(send, &frame).await?;
                    }
                    continue;
                }
                Ok(_) => continue,
                Err(RecvError::Lagged(_)) => {
                    if decisions && let Some(frame) = decisions_news(daemon, &mut told).await? {
                        write_frame(send, &frame).await?;
                    }
                }
                Err(RecvError::Closed) => return Ok(()),
            },
            news = runs.recv() => {
                let waiting = match news {
                    Ok(run::RunNews::Waiting) | Err(RecvError::Lagged(_)) => true,
                    Ok(_) => false,
                    Err(RecvError::Closed) => return Ok(()),
                };
                if decisions && waiting && let Some(frame) = decisions_news(daemon, &mut told).await? {
                    write_frame(send, &frame).await?;
                }
                continue;
            }
            frame = reader.next::<Value>() => {
                if !matches!(frame, Ok(Some(_))) {
                    return Ok(());
                }
                continue;
            }
        }
        tokio::time::sleep(SETTLE).await;
        changes.borrow_and_update();
        hosts.borrow_and_update();
        let (page, more) = list_page(daemon, limit, None).await?;
        let changed: Vec<SessionInfo> = page.iter().filter(|s| sent.get(&s.id) != Some(*s)).cloned().collect();
        // Gone from the page is not gone: only a file that went away is.
        let on_page: std::collections::HashSet<&str> = page.iter().map(|s| s.id.as_str()).collect();
        let removed: Vec<String> = sent
            .keys()
            .filter(|id| {
                !on_page.contains(id.as_str())
                    && !daemon.hosted.knows(id)
                    && (!daemon.policy.enabled(agents::claude::ID)
                        || sessions::find_session_file(&daemon.projects_dir, id).is_err())
            })
            .cloned()
            .collect();
        for s in &changed {
            sent.insert(s.id.clone(), s.clone());
        }
        for id in &removed {
            sent.remove(id);
        }
        if more {
            older_pins(daemon, &mut sent, send).await?;
        }
        if changed.is_empty() && removed.is_empty() {
            continue;
        }
        write_frame(send, &Response::SessionsChanged { sessions: changed, removed }).await?;
        // A run that ended took what it waited on with it.
        if decisions && let Some(frame) = decisions_news(daemon, &mut told).await? {
            write_frame(send, &frame).await?;
        }
    }
}

fn ensure_claude_enabled(daemon: &Daemon) -> Result<()> {
    if !daemon.policy.enabled(agents::claude::ID) {
        bail!("Claude Code is disabled on this Mac");
    }
    Ok(())
}

fn check_disabled_hosted(daemon: &Daemon, session_id: &str) -> Result<()> {
    if let Some(agent) = daemon.hosted.any_agent_of(session_id)
        && !daemon.policy.enabled(&agent)
    {
        bail!("{} is disabled on this Mac", daemon.hosted.name(&agent));
    }
    Ok(())
}

fn desktop_state(presence: Option<DesktopPresence>, messages: Option<Vec<HeldMessage>>) -> Response {
    match presence {
        Some(p) => Response::DesktopState {
            open: true,
            busy: p.busy,
            surface: p.surface,
            compacts: p.compacts,
            settings: p.settings,
            compacting_since: p.compacting_since,
            steers: p.steers,
            hook_control: p.hook_control,
            waiting_for: p.waiting_for,
            messages,
        },
        None => Response::DesktopState {
            open: false,
            busy: false,
            surface: None,
            compacts: false,
            settings: None,
            compacting_since: None,
            steers: false,
            hook_control: None,
            waiting_for: None,
            messages: None,
        },
    }
}

/// The system prompt and tools as the transcript last recorded them; a transcript that can't be
/// read for it has none, and the stream goes on without.
async fn context_base(daemon: &Daemon, path: &Path) -> Option<Base> {
    let index = daemon.index.clone();
    let path = path.to_path_buf();
    match tokio::task::spawn_blocking(move || index.base(&path)).await {
        Ok(Ok(base)) => base,
        Ok(Err(error)) => {
            tracing::warn!(%error, "transcript not measured");
            None
        }
        Err(error) => {
            tracing::warn!(%error, "transcript not measured");
            None
        }
    }
}

fn base_frame(base: Base) -> Response {
    Response::ContextBase { system: base.system, tools: base.tools }
}

fn context_frame(context: ContextUsage) -> Response {
    Response::Context {
        tokens: context.tokens,
        window: context.window,
        parts: context.parts,
        compact_at: context.compact_at,
    }
}

fn permission_request(waiting: &PermissionAsk) -> Response {
    Response::PermissionRequest {
        request_id: waiting.request_id.clone(),
        tool_name: waiting.tool_name.clone(),
        input: waiting.input.clone(),
        tool_use_id: waiting.tool_use_id.clone(),
        description: waiting.description.clone(),
        ask: Some(waiting.ask.clone()),
        tool: Some(waiting.tool.clone()),
        parent_call: waiting.parent_call.clone(),
    }
}

pub(crate) fn new_uuid() -> Result<String> {
    let mut b = [0u8; 16];
    getrandom::fill(&mut b).map_err(|e| anyhow::anyhow!("rng: {e}"))?;
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = data_encoding::HEXLOWER.encode(&b);
    Ok(format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32]))
}

/// A session this daemon runs Claude in: listed as running until dropped, phones told both times.
struct RunningGuard<'a> {
    daemon: &'a Daemon,
    id: String,
}

impl<'a> RunningGuard<'a> {
    fn claim(daemon: &'a Daemon, id: &str, info: RunInfo) -> Result<Self> {
        {
            let mut running = daemon.running.lock().unwrap();
            if running.contains_key(id) {
                bail!("Claude is already running in this session");
            }
            running.insert(id.to_string(), info);
        }
        daemon.changes.touch();
        Ok(Self { daemon, id: id.to_string() })
    }
}

impl Drop for RunningGuard<'_> {
    fn drop(&mut self) {
        self.daemon.running.lock().unwrap().remove(&self.id);
        self.daemon.changes.touch();
    }
}

fn request_kind(r: &Request) -> &'static str {
    match r {
        Request::Hello => "hello",
        Request::Pair { .. } => "pair",
        Request::ListSessions { .. } => "list_sessions",
        Request::WatchSessions { .. } => "watch_sessions",
        Request::Subscribe { .. } => "subscribe",
        Request::History { .. } => "history",
        Request::Run { .. } => "run",
        Request::AttachRun { .. } => "attach_run",
        Request::Start { .. } => "start",
        Request::RunInput { .. } => "run_input",
        Request::Reply { .. } => "reply",
        Request::Search { .. } => "search",
        Request::Desktop { .. } => "desktop",
        Request::Pin { .. } => "pin",
        Request::Upload { .. } => "upload",
        Request::ListFolders { .. } => "list_folders",
        Request::ListCommands { .. } => "list_commands",
        Request::ListAgents => "list_agents",
        Request::ListModels { .. } => "list_models",
        Request::SetPush { .. } => "set_push",
        Request::TestPush => "test_push",
        Request::DecisionRoute { .. } => "decision_route",
        Request::Update { .. } => "update",
        Request::Image { .. } => "image",
        Request::WithdrawMessage { .. } => "withdraw_message",
        Request::EditMessage { .. } => "edit_message",
        Request::SendMessageNow { .. } => "send_message_now",
        Request::ClaudeInventory => "claude_inventory",
        Request::ClaudeRead { .. } => "claude_read",
        Request::ClaudeWrite { .. } => "claude_write",
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn uuid_shape() {
        let id = super::new_uuid().unwrap();
        assert_eq!(id.len(), 36);
        assert_eq!(&id[14..15], "4");
        assert!(crate::sessions::is_valid_session_id(&id));
    }

    #[test]
    fn a_client_far_behind_gets_the_end() {
        use super::backlog_start;
        // Close enough to the end: everything since its kept lines.
        assert_eq!(backlog_start(Some(80), Some(50), 100), 80);
        // Further back than `tail`: the last `tail` lines, as a client that kept nothing gets.
        assert_eq!(backlog_start(Some(10), Some(50), 100), 50);
        assert_eq!(backlog_start(None, Some(50), 100), 50);
        assert_eq!(backlog_start(None, Some(500), 100), 0);
        // A client that didn't give `tail` gets everything, as it always did.
        assert_eq!(backlog_start(Some(10), None, 100), 10);
        assert_eq!(backlog_start(None, None, 100), 0);
        // Past the end, so that the client learns the transcript got shorter.
        assert_eq!(backlog_start(Some(120), Some(50), 100), 120);
    }
}
