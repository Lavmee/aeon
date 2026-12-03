//! Runs the Claude Code CLI headless and bridges it to a client stream: the one the run began on,
//! or one that took it over after that one was lost (`Request::AttachRun`).
//!
//! The CLI speaks the same stdin/stdout protocol the Agent SDKs use:
//! `--input-format stream-json --output-format stream-json`, and with
//! `--permission-prompt-tool stdio` it asks for tool permission with
//! `control_request{subtype:"can_use_tool"}` and waits for a `control_response`.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

use aeon_proto::decision::Reply;
use aeon_proto::run::RunEvent;
use aeon_proto::{DesktopDecision, FrameReader, Response, RunInput, write_frame};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::process::{ChildStdin, Command};
use tokio::sync::{mpsc, oneshot};
use tokio::time::Instant;

use crate::agents::claude;
use crate::desktop::PermissionAsk;

pub const PERMISSION_MODES: &[&str] =
    &["default", "manual", "acceptEdits", "auto", "plan", "dontAsk", "bypassPermissions"];
/// What `claude --effort` takes.
pub const EFFORT_LEVELS: &[&str] = &["low", "medium", "high", "xhigh", "max"];

pub struct RunSpec {
    pub claude_bin: PathBuf,
    pub cwd: PathBuf,
    /// Folders Claude may read besides `cwd`: where phones' files are.
    pub read_dirs: Vec<PathBuf>,
    /// Where the subscription's limits Claude reports go.
    pub limits: std::sync::Arc<crate::limits::Limits>,
    /// Where the slash commands Claude lists go, for phones' composers.
    pub commands: std::sync::Arc<crate::commands::Commands>,
    /// Where the models Claude lists for its picker go, for phones' model menus.
    pub models: std::sync::Arc<crate::models::Models>,
    /// Hears each turn's end, and what Claude asks while no client follows, for pushes.
    pub news: tokio::sync::broadcast::Sender<RunNews>,
    /// Resume this session, or create it with this id when `new_session`.
    pub session_id: String,
    pub new_session: bool,
    pub prompt: String,
    pub permission_mode: Option<String>,
    pub model: Option<String>,
    /// Whether Claude thinks before it answers; the Mac's settings decide when `None`.
    pub thinking: Option<bool>,
    /// `--effort`; the model's default when `None`.
    pub effort: Option<String>,
    /// Fast mode, for a model that has it.
    pub fast: bool,
    /// The client comes back with `AttachRun` if it loses the stream (`Request::Run::rejoins`).
    pub rejoins: bool,
    /// Phones' messages that wait for the turn to end.
    pub held: std::sync::Arc<crate::held::Held>,
    /// The projects folder and the index that counts transcripts' lines, for the line each
    /// `result` came at (`aeon_transcript_lines`). None where there is no transcript to count.
    pub transcripts: Option<(PathBuf, std::sync::Arc<crate::index::Index>)>,
    /// What Claude waits on in this run, kept current for the daemon's list of decisions across
    /// sessions; `RunNews::Waiting` says when it changed.
    pub asks: Asks,
}

/// The permission requests a run's Claude waits on, as the daemon reads them.
pub type Asks = std::sync::Arc<std::sync::Mutex<Vec<PermissionAsk>>>;

/// Settings for `--settings` over the Mac's, for this run: thinking on or off, and fast mode,
/// which Claude Code takes from a run of the Agent SDK's kind only so. None when there are none.
fn run_settings(thinking: Option<bool>, fast: bool) -> Option<String> {
    let mut settings = serde_json::Map::new();
    if let Some(thinking) = thinking {
        settings.insert("alwaysThinkingEnabled".into(), thinking.into());
    }
    if fast {
        settings.insert("fastMode".into(), true.into());
    }
    (!settings.is_empty()).then(|| Value::Object(settings).to_string())
}

/// A partial event as a client of Claude's own messages takes it: only the main thread's thinking
/// (`claude::events::thinking`), without the empty signature a thought's start carries.
fn thought(msg: &Value) -> Option<Value> {
    claude::events::thinking(msg)?;
    let mut event = msg.get("event")?.clone();
    if let Some(block) = event.get_mut("content_block").and_then(Value::as_object_mut) {
        block.remove("signature");
    }
    Some(json!({ "type": "stream_event", "event": event }))
}

fn event(event: RunEvent) -> Response {
    Response::RunEvent { event }
}

/// The kinds of Claude's messages since its last `result`, for the log line of the next one: a
/// `result` with no `assistant` before it ended no turn of Claude's.
#[derive(Default)]
struct Trail(Vec<(String, usize)>);

impl Trail {
    fn note(&mut self, msg: &Value) {
        let kind = match msg.get("type").and_then(Value::as_str) {
            // Thousands in a long turn, and they only repeat the messages.
            Some("stream_event") => return,
            Some(kind) => match msg.get("subtype").and_then(Value::as_str) {
                Some(subtype) => format!("{kind}:{subtype}"),
                None => kind.to_string(),
            },
            None => "?".to_string(),
        };
        match self.0.last_mut() {
            Some((last, count)) if *last == kind => *count += 1,
            _ => self.0.push((kind, 1)),
        }
    }

    /// `system:init user assistant×3 user`, and a fresh trail for the next turn.
    fn take(&mut self) -> String {
        let kinds = std::mem::take(&mut self.0).into_iter().map(|(kind, count)| match count {
            1 => kind,
            count => format!("{kind}×{count}"),
        });
        kinds.collect::<Vec<_>>().join(" ")
    }
}

/// A `result` for a turn Claude Code never took: on resuming a session whose last process left a
/// command running in the background, it records the command's end in the transcript without a
/// turn, and still gives a `result` for it. A turn Claude takes on a notification has steps, and
/// one that failed tells the error.
fn ends_no_turn(result: &Value) -> bool {
    result.pointer("/origin/kind").and_then(Value::as_str) == Some("task-notification")
        && result.get("num_turns").and_then(Value::as_u64) == Some(0)
        && result.get("is_error").and_then(Value::as_bool) != Some(true)
}

/// How many complete lines the session's transcript has, numbered as phones get them: the line
/// a `result` came at. The transcript's stream may bring the turn's last records after the run's
/// `result`, and the phone puts the turn's end after them. Blocking.
fn transcript_lines(projects: &std::path::Path, index: &crate::index::Index, session: &str) -> Option<u64> {
    let path = crate::sessions::find_session_file(projects, session).ok()?;
    index.locate(&path, u64::MAX).ok().map(|(_, count)| count)
}

/// A `result` as the log keeps it: without Claude's last words and the token counts.
fn turn_end(result: &Value) -> String {
    let mut result = result.clone();
    if let Some(fields) = result.as_object_mut() {
        for noise in ["type", "result", "usage", "modelUsage", "session_id", "uuid"] {
            fields.remove(noise);
        }
    }
    result.to_string()
}

pub fn validate_model(model: &str) -> Result<()> {
    if model.is_empty() || model.len() > 80 || !model.chars().all(|c| c.is_ascii_alphanumeric() || "-_.[]:".contains(c))
    {
        bail!("invalid model name");
    }
    Ok(())
}

/// How long Claude's permission requests wait for a client once the run's client is lost: a
/// phone takes the run over again (`AttachRun`) when its app is back in front.
const UNATTENDED: Duration = Duration::from_secs(60 * 60);

/// What Claude is told of a request nobody will answer.
const NOBODY: &str = "The remote client disconnected.";

/// What a run tells the daemon besides its client: for pushes, and for clients that follow the
/// decisions of every session.
#[derive(Clone, Debug)]
pub enum RunNews {
    /// A turn ended.
    TurnEnded { session: String },
    /// Claude asks for a permission while no client follows the run.
    Asks { session: String, ask: Box<PermissionAsk> },
    /// What Claude waits on in a run changed (`RunSpec::asks`).
    Waiting,
}

/// What the daemon gives a run besides its client's stream.
pub enum Control {
    /// A stream that takes the run over (`Request::AttachRun`).
    Join(Client),
    /// Input from a client that doesn't follow the run (`Request::RunInput`), and where to say
    /// whether it was taken.
    Input(RunInput, oneshot::Sender<Result<(), String>>),
    /// A client's reply to what Claude waits on (`Request::Reply`), and where to say whether it
    /// was taken.
    Reply(String, Reply, oneshot::Sender<Result<(), String>>),
}

/// The run's end of a client's stream: the frames for it, and what it says.
pub struct Client {
    frames: mpsc::UnboundedSender<Response>,
    said: mpsc::UnboundedReceiver<Said>,
    /// It may still answer and write; a client that closed its side only reads.
    sending: bool,
    /// It hears the run's events rather than Claude's own messages (`Request::Run::events`).
    events: bool,
}

/// The stream's end of a client, for `follow`.
pub struct ClientStream {
    frames: mpsc::UnboundedReceiver<Response>,
    said: mpsc::UnboundedSender<Said>,
}

/// What a client's stream tells its run.
enum Said {
    Input(RunInput),
    /// It closed its side: nothing more comes from it, but it reads on.
    Done,
    /// It is lost (the phone's app went to the background): it may come back with `AttachRun`.
    Gone,
}

/// A client of a run, both ends; with `events`, it hears the run's events rather than Claude's
/// own messages.
pub fn client(events: bool) -> (Client, ClientStream) {
    let (frames_tx, frames) = mpsc::unbounded_channel();
    let (said, said_rx) = mpsc::unbounded_channel();
    (Client { frames: frames_tx, said: said_rx, sending: true, events }, ClientStream { frames, said })
}

/// Carries a run's frames to a client's stream, and what the client sends to the run, until the
/// run ends or another client takes it over. The frames queue without a bound: a stalled stream
/// doesn't stall Claude, and a lost one shows itself by a write that fails.
pub async fn follow<R, W>(stream: ClientStream, input: &mut FrameReader<R>, out: &mut W)
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let ClientStream { mut frames, said } = stream;
    let mut reading = true;
    loop {
        tokio::select! {
            frame = frames.recv() => {
                // The run is over, or another client has it.
                let Some(frame) = frame else { return };
                if write_frame(out, &frame).await.is_err() {
                    let _ = said.send(Said::Gone);
                    return;
                }
            }
            line = input.next_raw(), if reading => match line {
                Ok(Some(line)) => match serde_json::from_str::<RunInput>(&line) {
                    Ok(input) => {
                        let _ = said.send(Said::Input(input));
                    }
                    // What a newer client sends that this daemon doesn't know: the run goes on.
                    Err(e) => tracing::warn!("unreadable run input: {e}"),
                },
                Ok(None) => {
                    let _ = said.send(Said::Done);
                    reading = false;
                }
                Err(_) => {
                    let _ = said.send(Said::Gone);
                    return;
                }
            },
        }
    }
}

/// Runs until the CLI exits, which it does once the turn under way and the messages that wait
/// for it are over and no client may send more: the client closed its side, or was lost. The
/// first client is `client`; one that takes the run over, and other clients' input, come through
/// `controls`. While no client follows, Claude's permission requests wait for one, up to
/// `UNATTENDED`.
pub async fn run(spec: RunSpec, client: Client, mut controls: mpsc::UnboundedReceiver<Control>) -> Result<()> {
    let mut cmd = Command::new(&spec.claude_bin);
    cmd.args([
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        // Claude's thinking as it comes, for the phone to show a line of it; the other partial
        // events are dropped here (see `claude::events::thinking`).
        "--include-partial-messages",
        "--permission-prompt-tool",
        "stdio",
    ]);
    if spec.new_session {
        cmd.args(["--session-id", &spec.session_id]);
    } else {
        cmd.args(["--resume", &spec.session_id]);
    }
    if let Some(mode) = &spec.permission_mode {
        cmd.args(["--permission-mode", mode]);
    }
    if let Some(model) = &spec.model {
        cmd.args(["--model", model]);
    }
    if let Some(effort) = &spec.effort {
        cmd.args(["--effort", effort]);
    }
    if let Some(settings) = run_settings(spec.thinking, spec.fast) {
        cmd.args(["--settings", &settings]);
    }
    for dir in &spec.read_dirs {
        // One `=` form each: the option takes a list, and would take what follows too.
        cmd.arg(format!("--add-dir={}", dir.display()));
    }
    cmd.current_dir(&spec.cwd)
        // The aeon mod stays out of runs this daemon drives itself.
        .env("AEON_DAEMON_RUN", "1")
        // Once its stdin closes, Claude finishes the work it left in the background, takes its
        // turn on it and exits, rather than ending that work once the wait passes a ceiling.
        .env("CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS", "0")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = cmd.spawn().with_context(|| format!("starting {}", spec.claude_bin.display()))?;
    tracing::info!(session = %spec.session_id, cwd = %spec.cwd.display(), new = spec.new_session, "claude started");

    let mut stdout = FrameReader::new(child.stdout.take().context("no stdout")?);
    let stderr = child.stderr.take().context("no stderr")?;
    let stderr_tail = tokio::spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        let mut tail = VecDeque::new();
        while let Ok(Some(line)) = lines.next_line().await {
            tracing::debug!(target: "claude_stderr", "{line}");
            if tail.len() == 20 {
                tail.pop_front();
            }
            tail.push_back(line);
        }
        tail.into_iter().collect::<Vec<_>>().join("\n")
    });

    let mut bridge = Bridge {
        stdin: child.stdin.take(),
        client: Some(client),
        pending: Vec::new(),
        // The prompt below begins a turn.
        in_turn: true,
        stopped: false,
        share: crate::limits::TurnShare::default(),
        limits: spec.limits.clone(),
        thinking: false,
        compacting_since: None,
        tasks: Vec::new(),
        parents: HashMap::new(),
        started_at_ms: crate::store::now_ms(),
        unattended_until: None,
        rejoins: spec.rejoins,
        next_req: 0,
        session_id: spec.session_id.clone(),
        held: spec.held.clone(),
        news: spec.news.clone(),
        asks: spec.asks.clone(),
    };
    bridge.share.begin(spec.limits.fresh_five_hour());
    let initialize =
        json!({"type":"control_request","request_id": bridge.req_id(),"request":{"subtype":"initialize","hooks":null}});
    bridge.write(&initialize).await;
    bridge.write(&user_message(&spec.prompt)).await;
    let mut trail = Trail::default();

    loop {
        // Without a client, what waits for one stops waiting in time: Claude's requests, and its
        // stdin, kept open for messages while its work goes on in the background.
        let unattended = bridge.client.is_none() && (!bridge.pending.is_empty() || bridge.stdin.is_some());
        let until = bridge.unattended_until.filter(|_| unattended);
        tokio::select! {
            msg = stdout.next::<Value>() => {
                let mut msg = match msg {
                    Ok(Some(msg)) => msg,
                    Ok(None) => break,
                    Err(e) => { tracing::warn!("unreadable CLI output: {e:#}"); continue; }
                };
                let kind = msg.get("type").and_then(Value::as_str).unwrap_or_default().to_string();
                let ends_turn = kind == "result";
                let mut next_line = None;
                if ends_turn {
                    let (before, result) = (trail.take(), turn_end(&msg));
                    if ends_no_turn(&msg) {
                        // The turn under way, if any, goes on: neither the run nor the client
                        // takes this for its end.
                        tracing::info!(session = %spec.session_id, %before, %result, "a result that ends no turn, left out");
                        continue;
                    }
                    tracing::info!(session = %spec.session_id, %before, %result, "turn ended");
                    if let Some((projects, index)) = spec.transcripts.clone() {
                        let session = spec.session_id.clone();
                        let counted = tokio::task::spawn_blocking(move || transcript_lines(&projects, &index, &session));
                        if let Ok(Some(lines)) = counted.await {
                            msg["aeon_transcript_lines"] = lines.into();
                            next_line = Some(lines);
                        }
                    }
                } else {
                    trail.note(&msg);
                }
                if !bridge.in_turn && matches!(kind.as_str(), "assistant" | "user" | "stream_event") {
                    // A turn of Claude's own: its work in the background has ended.
                    bridge.turn_began();
                }
                // What the message tells a client of the run's events; the message itself, as a
                // client of Claude's own messages hears it, after.
                let mut events = Vec::new();
                let raw = match kind.as_str() {
                    "control_request" => {
                        let id = msg.get("request_id").and_then(Value::as_str).unwrap_or_default().to_string();
                        let req = msg.get("request").cloned().unwrap_or(Value::Null);
                        if req.get("subtype").and_then(Value::as_str) == Some("can_use_tool") {
                            bridge.ask(id, &req).await;
                        } else {
                            let sub = req.get("subtype").and_then(Value::as_str).unwrap_or("?");
                            let error = json!({"type":"control_response","response":{"subtype":"error","request_id": id,"error": format!("aeond does not handle {sub}")}});
                            bridge.write(&error).await;
                        }
                        None
                    }
                    // The answer to `initialize` lists the slash commands this folder has, and
                    // the models.
                    "control_response" => {
                        spec.commands.observe_run(&spec.cwd.to_string_lossy(), &msg);
                        spec.models.observe_run(&msg);
                        None
                    }
                    "system" if msg.get("subtype").and_then(Value::as_str) == Some("commands_changed") => {
                        spec.commands.observe_run(&spec.cwd.to_string_lossy(), &msg);
                        None
                    }
                    "system" if matches!(msg.get("subtype").and_then(Value::as_str), Some("task_started" | "task_notification")) => {
                        bridge.task(&msg);
                        events.push(bridge.tasks());
                        Some(msg)
                    }
                    "rate_limit_event" => {
                        let windows = crate::limits::run_event_windows(&msg);
                        bridge.share.read(&windows);
                        spec.limits.observe(windows);
                        Some(msg)
                    }
                    // Of the partial events, Claude's thinking alone: the rest is in the messages.
                    "stream_event" => {
                        if let Some(thinking) = claude::events::thinking(&msg) {
                            bridge.thinking = true;
                            events.push(event(thinking));
                        }
                        bridge.wants_messages().then(|| thought(&msg)).flatten()
                    }
                    // Claude saying that it is there while it waits on work in the background:
                    // nothing for a client.
                    "keep_alive" => None,
                    // Claude no longer waits on what it asked: the turn was stopped, say.
                    "control_cancel_request" => {
                        if let Some(id) = msg.get("request_id").and_then(Value::as_str)
                            && bridge.withdraw(id)
                        {
                            events.push(Response::PermissionResolved { request_id: id.to_string() });
                        }
                        Some(msg)
                    }
                    _ => {
                        events.extend(claude::events::started(&msg).map(event));
                        if let Some(compacting) = claude::events::compacting(&msg) {
                            events.extend(bridge.compacting(compacting));
                        }
                        bridge.parents.extend(claude::events::calls_under(&msg));
                        if claude::events::ends_a_block(&msg) || ends_turn {
                            events.extend(bridge.thought_ended());
                        }
                        if ends_turn {
                            // Nobody listening is fine.
                            let _ = spec.news.send(RunNews::TurnEnded { session: spec.session_id.clone() });
                            events.push(bridge.turn_end(&msg, next_line));
                        }
                        // What the phone draws, without the pictures' bytes.
                        if bridge.wants_messages() {
                            crate::light::lighten(&mut msg);
                        }
                        Some(msg)
                    }
                };
                if ends_turn {
                    bridge.turn_ended().await;
                }
                bridge.tell_claude(raw, events);
            }
            said = next_said(&mut bridge.client) => bridge.heard(said).await,
            Some(control) = controls.recv() => match control {
                Control::Join(client) => {
                    tracing::info!(session = %spec.session_id, "run taken over by another stream");
                    bridge.join(client);
                }
                Control::Input(input, reply) => {
                    let _ = reply.send(bridge.heard_elsewhere(input).await);
                }
                Control::Reply(request_id, reply, taken) => {
                    let _ = taken.send(bridge.replied(request_id, reply).await);
                }
            },
            _ = tokio::time::sleep_until(until.unwrap_or_else(Instant::now)), if until.is_some() => {
                tracing::info!(session = %spec.session_id, "no client came back for the run");
                bridge.give_up().await;
            }
        }
    }

    spec.held.clear(&spec.session_id);
    drop(bridge.stdin.take());
    let status = child.wait().await?;
    let stderr_tail = stderr_tail.await.unwrap_or_default();
    tracing::info!(session = %spec.session_id, ?status, "claude exited");
    if !status.success() && !stderr_tail.is_empty() {
        bridge.tell(Response::Error { message: stderr_tail });
    }
    let finished = Response::RunFinished { session_id: Some(spec.session_id), exit_code: status.code() };
    bridge.tell(finished.clone());
    // Clients that came to take the run over as it ended hear that it did.
    controls.close();
    while let Ok(late) = controls.try_recv() {
        match late {
            Control::Join(client) => {
                let _ = client.frames.send(finished.clone());
            }
            Control::Input(_, reply) | Control::Reply(_, _, reply) => {
                let _ = reply.send(Err("Claude has finished in this session".into()));
            }
        }
    }
    Ok(())
}

/// What the client says next; never, while there is none.
async fn next_said(client: &mut Option<Client>) -> Option<Said> {
    match client {
        Some(client) => client.said.recv().await,
        None => std::future::pending().await,
    }
}

/// Claude's stdin and the client that follows the run, if one does.
struct Bridge {
    stdin: Option<ChildStdin>,
    client: Option<Client>,
    /// The permission requests Claude waits on, in the order they came.
    pending: Vec<Ask>,
    /// A turn runs. Messages that come meanwhile wait in `held`.
    in_turn: bool,
    /// Someone stopped the turn under way.
    stopped: bool,
    /// How far the turn under way moves the five-hour limit.
    share: crate::limits::TurnShare,
    /// The limits as last read, for where a turn's share starts.
    limits: std::sync::Arc<crate::limits::Limits>,
    /// Claude is in a thought of its main thread.
    thinking: bool,
    /// Since when Claude compacts the conversation, while it does.
    compacting_since: Option<u64>,
    /// Claude's tasks under way, by id, with the event that began each: those left in the
    /// background outlive the turn, Claude stays for them and takes a turn of its own as each
    /// ends. A client that takes the run over is told them again.
    tasks: Vec<(String, Value)>,
    /// The calls subagents made, each with the call that started its subagent.
    parents: HashMap<String, String>,
    started_at_ms: u64,
    /// While no client follows: when Claude's requests, and its stdin, stop waiting for one.
    unattended_until: Option<Instant>,
    /// A lost client may come back for the run: its requests wait for it.
    rejoins: bool,
    next_req: u64,
    session_id: String,
    held: std::sync::Arc<crate::held::Held>,
    news: tokio::sync::broadcast::Sender<RunNews>,
    /// `pending`, as the daemon reads it.
    asks: Asks,
}

/// A permission request Claude waits on: its tool input, the frame that asks a client, and how
/// the daemon lists it.
struct Ask {
    id: String,
    input: Value,
    frame: Response,
    public: PermissionAsk,
}

impl Bridge {
    fn req_id(&mut self) -> String {
        self.next_req += 1;
        format!("ccr_{}", self.next_req)
    }

    async fn write(&mut self, msg: &Value) {
        write_line(&mut self.stdin, msg).await;
    }

    /// Tells the daemon what Claude waits on now.
    fn publish(&self) {
        *self.asks.lock().unwrap() = self.pending.iter().map(|ask| ask.public.clone()).collect();
        // Nobody listening is fine.
        let _ = self.news.send(RunNews::Waiting);
    }

    /// A client could still answer Claude or write to it.
    fn listened(&self) -> bool {
        self.client.as_ref().is_some_and(|client| client.sending)
    }

    /// The client takes Claude's own messages, not the run's events.
    fn wants_messages(&self) -> bool {
        self.client.as_ref().is_some_and(|client| !client.events)
    }

    /// What one of Claude's messages tells the client: the run's events, or the message itself.
    fn tell_claude(&mut self, message: Option<Value>, events: Vec<Response>) {
        let Some(wants_events) = self.client.as_ref().map(|client| client.events) else { return };
        if wants_events {
            for frame in events {
                self.tell(frame);
            }
        } else if let Some(message) = message {
            self.tell(Response::Claude { event: message });
        }
    }

    /// A frame for the client, if one follows; one that can't take it is lost.
    fn tell(&mut self, frame: Response) {
        if let Some(client) = &self.client
            && client.frames.send(frame).is_err()
        {
            self.lost();
        }
    }

    /// The client is lost: what Claude asks waits for one to take the run over.
    fn lost(&mut self) {
        if self.client.take().is_some() {
            tracing::info!(session = %self.session_id, "run's client lost; Claude goes on");
        }
        // A client from before `AttachRun` never comes back: what Claude asks is denied at once.
        let wait = if self.rejoins { UNATTENDED } else { Duration::ZERO };
        self.unattended_until = Some(Instant::now() + wait);
        self.wind_down();
    }

    /// Another client takes the run over: it hears where the run is, what Claude waits on and
    /// what it left in the background; the one it had hears no more of it.
    fn join(&mut self, client: Client) {
        let mut frames = vec![Response::RunAttached { started_at_ms: self.started_at_ms, in_turn: self.in_turn }];
        frames.extend(self.pending.iter().map(|ask| ask.frame.clone()));
        if client.events {
            if !self.tasks.is_empty() {
                frames.push(self.tasks());
            }
            frames.extend(self.compacting_since.map(|since| event(RunEvent::Compacting { since_ms: Some(since) })));
        } else {
            frames.extend(self.tasks.iter().map(|(_, event)| Response::Claude { event: event.clone() }));
        }
        self.client = Some(client);
        self.unattended_until = None;
        // It took the run over, so it can again.
        self.rejoins = true;
        for frame in frames {
            self.tell(frame);
        }
    }

    /// Once no turn runs and no client may write any more, Claude has nothing left to do: its
    /// stdin closes, and it exits once its work in the background is over. A lost client may
    /// still come back and write while that work goes on.
    fn wind_down(&mut self) {
        let comes_back = self.client.is_none() && self.rejoins;
        if !self.in_turn && !self.listened() && (self.tasks.is_empty() || !comes_back) {
            self.stdin = None;
        }
    }

    /// A task of Claude's began or ended.
    fn task(&mut self, event: &Value) {
        let Some(id) = event.get("task_id").and_then(Value::as_str) else { return };
        self.tasks.retain(|(task, _)| task != id);
        if event.get("subtype").and_then(Value::as_str) == Some("task_started") {
            self.tasks.push((id.to_string(), event.clone()));
        } else {
            self.wind_down();
        }
    }

    /// The tasks under way, as clients list them.
    fn tasks(&self) -> Response {
        event(RunEvent::Tasks {
            tasks: self.tasks.iter().filter_map(|(_, started)| claude::events::task(started)).collect(),
        })
    }

    /// A turn begins while none ran: on a message, or Claude's own.
    fn turn_began(&mut self) {
        self.in_turn = true;
        self.stopped = false;
        self.share.begin(self.limits.fresh_five_hour());
        self.tell_claude(None, vec![event(RunEvent::TurnStarted)]);
    }

    /// The thought under way, if one is, has ended.
    fn thought_ended(&mut self) -> Option<Response> {
        std::mem::take(&mut self.thinking).then(|| event(RunEvent::ThinkingEnded))
    }

    /// Claude compacts the conversation, or no longer does: a client hears of a change.
    fn compacting(&mut self, compacting: bool) -> Option<Response> {
        if compacting == self.compacting_since.is_some() {
            return None;
        }
        self.compacting_since = compacting.then(crate::store::now_ms);
        Some(event(RunEvent::Compacting { since_ms: self.compacting_since }))
    }

    /// The end of the turn under way, as its `result` and the run's own measures tell it.
    fn turn_end(&self, result: &Value, next_line: Option<u64>) -> Response {
        let end = claude::events::turn_end(result, self.stopped);
        // A subscription pays nothing per turn: the share of its limit stands for the price.
        let limited = self.share.read_any() || self.limits.known();
        event(RunEvent::TurnEnded {
            outcome: end.outcome,
            error: end.error,
            duration_ms: end.duration_ms,
            steps: end.steps,
            limit_share: self.share.share(),
            session_cost_usd: end.session_cost_usd.filter(|_| !limited),
            next_line,
        })
    }

    /// Claude no longer waits on what it asked; false when it didn't.
    fn withdraw(&mut self, request_id: &str) -> bool {
        let before = self.pending.len();
        self.pending.retain(|ask| ask.id != request_id);
        let withdrawn = self.pending.len() < before;
        if withdrawn {
            self.publish();
        }
        withdrawn
    }

    /// No client came back in time: Claude's requests are denied, and nothing more is waited
    /// for a client.
    async fn give_up(&mut self) {
        self.deny_pending().await;
        self.rejoins = false;
        self.unattended_until = None;
        self.wind_down();
    }

    /// Claude asks to use a tool: the client answers. While none follows, the request waits for
    /// one, and phones are told; a client that closed its side can't answer.
    async fn ask(&mut self, id: String, req: &Value) {
        let waits = self.client.is_none() && self.unattended_until.is_some_and(|until| Instant::now() < until);
        if !self.listened() && !waits {
            self.write(&deny(&id, NOBODY)).await;
            return;
        }
        let input = req.get("input").cloned().unwrap_or_else(|| json!({}));
        let parent_call =
            req.get("tool_use_id").and_then(Value::as_str).and_then(|call| self.parents.get(call)).cloned();
        let frame = permission_request(id.clone(), req, parent_call.clone());
        let Response::PermissionRequest {
            tool_name, tool_use_id, description, tool: Some(tool), ask: Some(asked), ..
        } = &frame
        else {
            unreachable!()
        };
        let public = PermissionAsk {
            request_id: id.clone(),
            tool: tool.clone(),
            ask: asked.clone(),
            tool_name: tool_name.clone(),
            input: input.clone(),
            tool_use_id: tool_use_id.clone(),
            description: description.clone(),
            parent_call,
            asked_at_ms: crate::store::now_ms(),
        };
        self.pending.push(Ask { id, input, frame: frame.clone(), public: public.clone() });
        self.publish();
        self.tell(frame);
        if self.client.is_none() {
            let _ = self.news.send(RunNews::Asks { session: self.session_id.clone(), ask: Box::new(public) });
        }
    }

    /// Denies what Claude waits on: nobody will answer it.
    async fn deny_pending(&mut self) {
        let pending = std::mem::take(&mut self.pending);
        if pending.is_empty() {
            return;
        }
        self.publish();
        for ask in pending {
            self.write(&deny(&ask.id, NOBODY)).await;
        }
    }

    /// Answers what Claude waits on; false when it no longer waits for that.
    async fn decide(
        &mut self,
        request_id: &str,
        allow: bool,
        message: Option<String>,
        updated_input: Option<Value>,
        updated_permissions: Option<Value>,
    ) -> bool {
        let Some(at) = self.pending.iter().position(|ask| ask.id == request_id) else { return false };
        let original_input = self.pending.remove(at).input;
        self.publish();
        let reply = if allow {
            let mut response = json!({"behavior":"allow","updatedInput": updated_input.unwrap_or(original_input)});
            if let Some(updates) = updated_permissions {
                response["updatedPermissions"] = updates;
            }
            json!({"type":"control_response","response":{"subtype":"success","request_id": request_id,"response": response}})
        } else {
            deny(request_id, message.as_deref().unwrap_or("Denied from the remote client."))
        };
        self.write(&reply).await;
        true
    }

    /// A message for Claude: at once between turns, after the turn under way during one.
    async fn message(&mut self, text: String, id: Option<String>) -> Result<(), String> {
        if self.stdin.is_none() {
            // A client that came as Claude was finishing the run.
            return Err("Claude has finished; send the message again".into());
        }
        if self.in_turn {
            let id = id.unwrap_or_else(|| self.req_id());
            self.held.push(&self.session_id, id, text);
        } else {
            self.write(&user_message(&text)).await;
            self.turn_began();
        }
        Ok(())
    }

    async fn interrupt(&mut self) {
        if self.in_turn {
            self.stopped = true;
        }
        let interrupt = json!({"type":"control_request","request_id": self.req_id(),"request":{"subtype":"interrupt"}});
        self.write(&interrupt).await;
    }

    /// A client's reply to what Claude waits on, put in Claude Code's terms.
    async fn replied(&mut self, request_id: String, reply: Reply) -> Result<(), String> {
        let Some(ask) = self.pending.iter().find(|ask| ask.id == request_id) else {
            return Err("this permission request is no longer waiting".into());
        };
        let input = &ask.public.input;
        let verdict = claude::verdict(reply, &claude::tool(&ask.public.tool_name, input), input)?;
        if verdict.decision == DesktopDecision::Ask {
            return Err("Claude runs here with no window of its own to leave it to".into());
        }
        let decision = RunInput::PermissionDecision {
            request_id,
            allow: verdict.decision == DesktopDecision::Allow,
            message: verdict.message,
            updated_input: verdict.updated_input,
            updated_permissions: verdict.updated_permissions,
        };
        self.heard_elsewhere(decision).await
    }

    /// Input from a client that doesn't follow the run: a notification's decision, another
    /// window's message. The client that follows hears a decision was made.
    async fn heard_elsewhere(&mut self, input: RunInput) -> Result<(), String> {
        match input {
            RunInput::PermissionDecision { request_id, allow, message, updated_input, updated_permissions } => {
                if !self.decide(&request_id, allow, message, updated_input, updated_permissions).await {
                    return Err("this permission request is no longer waiting".into());
                }
                tracing::info!(session = %self.session_id, %request_id, allow, "run decision from another client");
                self.tell(Response::PermissionResolved { request_id });
                Ok(())
            }
            RunInput::Message { text, id } => self.message(text, id).await,
            RunInput::Interrupt => {
                self.interrupt().await;
                Ok(())
            }
        }
    }

    /// The turn ended. The next message that waited is a turn of its own, and Claude has it
    /// before the client hears the turn ended: taking it back from now on fails, and the client,
    /// told so before the turn's result, keeps its side open to answer what Claude asks in it.
    async fn turn_ended(&mut self) {
        if let Some((id, text)) = self.held.pop(&self.session_id) {
            self.write(&user_message(&text)).await;
            self.in_turn = true;
            self.stopped = false;
            self.share.begin_next();
            self.tell(Response::MessageSent { id });
        } else {
            self.in_turn = false;
            self.wind_down();
        }
    }

    async fn heard(&mut self, said: Option<Said>) {
        match said {
            Some(Said::Input(RunInput::PermissionDecision {
                request_id,
                allow,
                message,
                updated_input,
                updated_permissions,
            })) => {
                if !self.decide(&request_id, allow, message, updated_input, updated_permissions).await {
                    tracing::warn!(%request_id, "decision for unknown permission request");
                }
            }
            Some(Said::Input(RunInput::Message { text, id })) => {
                if let Err(message) = self.message(text, id).await {
                    self.tell(Response::Error { message });
                }
            }
            Some(Said::Input(RunInput::Interrupt)) => self.interrupt().await,
            Some(Said::Done) => {
                // The client is done sending: the current turn finishes, and those of the
                // messages that still wait, then Claude exits.
                if let Some(client) = &mut self.client {
                    client.sending = false;
                }
                self.deny_pending().await;
                self.wind_down();
            }
            Some(Said::Gone) | None => self.lost(),
        }
    }
}

fn permission_request(request_id: String, req: &Value, parent_call: Option<String>) -> Response {
    let s = |k: &str| req.get(k).and_then(Value::as_str).map(str::to_string);
    let tool = claude::tool(&s("tool_name").unwrap_or_default(), req.get("input").unwrap_or(&Value::Null));
    Response::PermissionRequest {
        request_id,
        tool_name: s("tool_name").unwrap_or_default(),
        input: req.get("input").cloned().unwrap_or(Value::Null),
        tool_use_id: s("tool_use_id"),
        description: s("description").or_else(|| s("title")).or_else(|| s("decision_reason")),
        ask: Some(claude::ask(&tool)),
        tool: Some(tool),
        parent_call,
    }
}

fn deny(request_id: &str, message: &str) -> Value {
    json!({"type":"control_response","response":{"subtype":"success","request_id": request_id,
        "response":{"behavior":"deny","message": message}}})
}

fn user_message(text: &str) -> Value {
    json!({"type":"user","message":{"role":"user","content": text},"parent_tool_use_id": null,"session_id":"default"})
}

async fn write_line(stdin: &mut Option<ChildStdin>, msg: &Value) {
    let Some(w) = stdin.as_mut() else { return };
    let mut buf = msg.to_string().into_bytes();
    buf.push(b'\n');
    if let Err(e) = async {
        w.write_all(&buf).await?;
        w.flush().await
    }
    .await
    {
        tracing::warn!("writing to claude stdin: {e}");
        *stdin = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use aeon_proto::decision::QuestionReply;

    fn fake_spec(held: std::sync::Arc<crate::held::Held>, news: tokio::sync::broadcast::Sender<RunNews>) -> RunSpec {
        RunSpec {
            claude_bin: std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../scripts/fake-claude.py"),
            cwd: std::env::temp_dir(),
            read_dirs: Vec::new(),
            limits: Default::default(),
            commands: std::sync::Arc::new(crate::commands::Commands::load(None)),
            models: std::sync::Arc::new(crate::models::Models::load(None)),
            news,
            session_id: crate::server::new_uuid().unwrap(),
            new_session: true,
            prompt: "one".into(),
            permission_mode: None,
            model: None,
            thinking: None,
            effort: None,
            fast: false,
            rejoins: true,
            held,
            transcripts: None,
            asks: Asks::default(),
        }
    }

    /// A run of the fake Claude: a message that comes during a turn waits for it to end and goes
    /// as a turn of its own; one taken back meanwhile never reaches Claude.
    #[tokio::test]
    async fn messages_during_a_turn_wait_for_it_and_can_be_taken_back() {
        let held = std::sync::Arc::new(crate::held::Held::default());
        let spec = fake_spec(held.clone(), tokio::sync::broadcast::channel(4).0);
        let session = spec.session_id.clone();
        let (mut to_run, run_in) = tokio::io::duplex(1 << 16);
        let (mut run_out, from_run) = tokio::io::duplex(1 << 16);
        let task = tokio::spawn(async move {
            let mut input = FrameReader::new(run_in);
            let (client, stream) = client(false);
            let (_joins, joined) = mpsc::unbounded_channel();
            let (outcome, ()) = tokio::join!(run(spec, client, joined), follow(stream, &mut input, &mut run_out));
            outcome
        });
        let mut replies = FrameReader::new(from_run);
        let mut said = Vec::new();
        // Answers each permission and notes what Claude said, until a turn's result.
        async fn turn(
            replies: &mut FrameReader<tokio::io::DuplexStream>,
            to_run: &mut tokio::io::DuplexStream,
            said: &mut Vec<String>,
            before_answer: impl AsyncFnOnce(&mut tokio::io::DuplexStream),
        ) {
            let mut before_answer = Some(before_answer);
            loop {
                match replies.next::<Response>().await.unwrap().unwrap() {
                    Response::PermissionRequest { request_id, tool, .. } => {
                        // The phone's card reads the call from the timeline's tool, not Claude's input.
                        let kind = tool.map(|tool| tool.kind);
                        assert!(matches!(kind, Some(aeon_proto::timeline::ToolKind::Command { .. })), "{kind:?}");
                        if let Some(first) = before_answer.take() {
                            first(to_run).await;
                        }
                        let allow = RunInput::PermissionDecision {
                            request_id,
                            allow: true,
                            message: None,
                            updated_input: None,
                            updated_permissions: None,
                        };
                        write_frame(to_run, &allow).await.unwrap();
                    }
                    Response::Claude { event } if event["type"] == "assistant" => said.push(event.to_string()),
                    Response::MessageSent { id } => said.push(format!("sent {id}")),
                    Response::Claude { event } if event["type"] == "result" => return,
                    _ => {}
                }
            }
        }
        let message = |text: &str, id: &str| RunInput::Message { text: text.into(), id: Some(id.into()) };
        turn(&mut replies, &mut to_run, &mut said, async |to_run: &mut tokio::io::DuplexStream| {
            // Claude waits for an answer: its turn runs.
            write_frame(to_run, &message("two", "m2")).await.unwrap();
            write_frame(to_run, &message("three", "m3")).await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert!(held.withdraw(&session, "m3"));
        })
        .await;
        assert!(!held.withdraw(&session, "m2"), "it went once the turn ended");
        // The client hears it went before the turn's result: it keeps its side open, and answers
        // what Claude asks in the turn that follows.
        assert_eq!(said.last().map(String::as_str), Some("sent m2"));
        turn(&mut replies, &mut to_run, &mut said, async |_: &mut tokio::io::DuplexStream| {}).await;
        assert!(!said.last().unwrap().starts_with("sent"), "nothing more waited");
        // The client closes its side: nothing waits, so the run ends, and the client hears it.
        drop(to_run);
        loop {
            if let Response::RunFinished { exit_code, .. } = replies.next::<Response>().await.unwrap().unwrap() {
                assert_eq!(exit_code, Some(0));
                break;
            }
        }
        task.await.unwrap().unwrap();
        let text = said.join("\n");
        assert!(text.contains("“one”") && text.contains("“two”"), "{text}");
        assert_eq!(text.matches("src/main.rs").count(), 2, "both turns' commands were allowed: {text}");
        assert!(!text.contains("“three”"), "taken back: {text}");
    }

    /// The frames of a client's stream until a permission request, or the run's end.
    async fn until_asked(stream: &mut ClientStream) -> Option<String> {
        loop {
            match tokio::time::timeout(Duration::from_secs(10), stream.frames.recv())
                .await
                .expect("the run went quiet")?
            {
                Response::PermissionRequest { request_id, .. } => return Some(request_id),
                Response::RunFinished { .. } => return None,
                _ => {}
            }
        }
    }

    /// What Claude says until the turn's result.
    async fn until_result(stream: &mut ClientStream) -> String {
        let mut said = String::new();
        loop {
            match tokio::time::timeout(Duration::from_secs(10), stream.frames.recv()).await.unwrap().unwrap() {
                Response::Claude { event } if event["type"] == "assistant" => said.push_str(&event.to_string()),
                Response::Claude { event } if event["type"] == "result" => return said,
                Response::Claude { event } if event["type"] == "keep_alive" => {
                    panic!("a keep-alive reached the client")
                }
                _ => {}
            }
        }
    }

    /// A phone's app goes to the background while Claude waits for an answer: Claude goes on
    /// waiting, and the phone that takes the run over is asked again and answers.
    #[tokio::test]
    async fn a_lost_client_comes_back_to_what_claude_asked() {
        let spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(4).0);
        let (first, mut first_stream) = client(false);
        let (joins, joined) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, joined));
        let asked = until_asked(&mut first_stream).await.unwrap();
        first_stream.said.send(Said::Gone).unwrap();
        drop(first_stream);
        tokio::time::sleep(Duration::from_millis(100)).await;

        let (again, mut stream) = client(false);
        joins.send(Control::Join(again)).unwrap();
        assert_eq!(until_asked(&mut stream).await.as_deref(), Some(asked.as_str()), "asked again");
        let allow = RunInput::PermissionDecision {
            request_id: asked,
            allow: true,
            message: None,
            updated_input: None,
            updated_permissions: None,
        };
        stream.said.send(Said::Input(allow)).unwrap();
        assert!(until_result(&mut stream).await.contains("src/main.rs"), "the command ran");
        stream.said.send(Said::Done).unwrap();
        assert!(until_asked(&mut stream).await.is_none(), "the run ends once its client is done");
        task.await.unwrap().unwrap();
    }

    /// The next frame for a client.
    async fn next_frame(stream: &mut ClientStream) -> Response {
        tokio::time::timeout(Duration::from_secs(10), stream.frames.recv())
            .await
            .expect("the run went quiet")
            .expect("the run left")
    }

    fn allowing(request_id: String) -> Said {
        Said::Input(RunInput::PermissionDecision {
            request_id,
            allow: true,
            message: None,
            updated_input: None,
            updated_permissions: None,
        })
    }

    /// The run's events a client of them hears until a turn ends, allowing what Claude asks; the
    /// end itself last.
    async fn events_of_a_turn(stream: &mut ClientStream) -> Vec<RunEvent> {
        let mut told = Vec::new();
        loop {
            match next_frame(stream).await {
                Response::Claude { event } => panic!("Claude's own message reached a client of events: {event}"),
                Response::PermissionRequest { request_id, .. } => stream.said.send(allowing(request_id)).unwrap(),
                Response::RunEvent { event } => {
                    let ended = matches!(event, RunEvent::TurnEnded { .. });
                    told.push(event);
                    if ended {
                        return told;
                    }
                }
                _ => {}
            }
        }
    }

    /// A client of the run's events hears Claude start, think and end its turn, with how far the
    /// turn moved the limit and no price for a subscription, and never Claude's own messages.
    #[tokio::test]
    async fn a_client_of_events_hears_the_turn_not_claudes_messages() {
        let mut spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(4).0);
        spec.prompt = "think".into();
        let session = spec.session_id.clone();
        let (first, mut stream) = client(true);
        let (_joins, joined) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, joined));

        let told = events_of_a_turn(&mut stream).await;
        assert_eq!(told[0], RunEvent::Started { session_id: session });
        let thinking = told.iter().position(|e| *e == RunEvent::ThinkingStarted).expect("the thought begins");
        let words = told.iter().position(|e| matches!(e, RunEvent::Thinking { .. })).expect("its words come");
        let ended = told.iter().position(|e| *e == RunEvent::ThinkingEnded).expect("the thought ends");
        assert!(thinking < words && words < ended, "{told:?}");
        let Some(RunEvent::TurnEnded { outcome, steps, session_cost_usd, .. }) = told.last() else { unreachable!() };
        assert_eq!((*outcome, *steps), (aeon_proto::run::TurnOutcome::Done, Some(2)));
        assert_eq!(*session_cost_usd, None, "Claude read the limits: a subscription pays nothing per turn");

        // The next turn starts from where the last one left the limit.
        stream.said.send(Said::Input(RunInput::Message { text: "two".into(), id: None })).unwrap();
        let told = events_of_a_turn(&mut stream).await;
        assert_eq!(told[0], RunEvent::TurnStarted, "a message between turns begins one");
        let Some(RunEvent::TurnEnded { limit_share, .. }) = told.last() else { unreachable!() };
        assert!(limit_share.is_some_and(|share| share > 0.0), "{limit_share:?}");
        stream.said.send(Said::Done).unwrap();
        assert!(until_asked(&mut stream).await.is_none());
        task.await.unwrap().unwrap();
    }

    /// A client of events that takes the run over midway is told what goes on: the compaction
    /// under way, the work in the background; and hears both end.
    #[tokio::test]
    async fn a_client_of_events_that_comes_back_is_told_what_goes_on() {
        let mut spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(4).0);
        spec.prompt = "compacting 1 background 2".into();
        let (first, mut first_stream) = client(true);
        let (joins, joined) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, joined));
        let since = loop {
            if let Response::RunEvent { event: RunEvent::Compacting { since_ms: Some(since) } } =
                next_frame(&mut first_stream).await
            {
                break since;
            }
        };
        first_stream.said.send(Said::Gone).unwrap();
        drop(first_stream);
        tokio::time::sleep(Duration::from_millis(100)).await;

        let (again, mut stream) = client(true);
        joins.send(Control::Join(again)).unwrap();
        assert!(matches!(next_frame(&mut stream).await, Response::RunAttached { in_turn: true, .. }));
        let Response::RunEvent { event } = next_frame(&mut stream).await else { panic!("the compaction isn't told") };
        assert_eq!(event, RunEvent::Compacting { since_ms: Some(since) }, "since it began, not since the client came");
        let told = events_of_a_turn(&mut stream).await;
        assert!(told.contains(&RunEvent::Compacting { since_ms: None }), "{told:?}");
        let Some(RunEvent::Tasks { tasks }) = told.iter().rev().find(|e| matches!(e, RunEvent::Tasks { .. })) else {
            panic!("the work isn't told: {told:?}")
        };
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].title.as_deref(), Some("Wait in the background"));

        // The work ends: the list empties, and Claude takes a turn of its own.
        let told = events_of_a_turn(&mut stream).await;
        assert_eq!(told[..2], [RunEvent::Tasks { tasks: vec![] }, RunEvent::TurnStarted], "{told:?}");
        stream.said.send(Said::Done).unwrap();
        assert!(until_asked(&mut stream).await.is_none(), "nothing is left: Claude exits");
        tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
    }

    /// Claude leaves work in the background and ends its turn: it stays for the work, a lost
    /// client takes the run over between turns and writes to it, and Claude answers the work's
    /// end with a turn of its own before it exits.
    #[tokio::test]
    async fn work_in_the_background_keeps_the_run_open() {
        let mut spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(4).0);
        spec.prompt = "background 2".into();
        let (first, mut first_stream) = client(false);
        let (joins, joined) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, joined));
        assert!(until_result(&mut first_stream).await.contains("Watching"));
        first_stream.said.send(Said::Gone).unwrap();
        drop(first_stream);
        tokio::time::sleep(Duration::from_millis(100)).await;

        let (again, mut stream) = client(false);
        joins.send(Control::Join(again)).unwrap();
        assert!(matches!(next_frame(&mut stream).await, Response::RunAttached { in_turn: false, .. }), "between turns");
        let Response::Claude { event } = next_frame(&mut stream).await else { panic!("the work isn't told") };
        assert_eq!(event["subtype"], "task_started");

        // A message meanwhile is a turn of its own at once.
        stream.said.send(Said::Input(RunInput::Message { text: "more".into(), id: Some("m".into()) })).unwrap();
        let asked = until_asked(&mut stream).await.unwrap();
        let allow = RunInput::PermissionDecision {
            request_id: asked,
            allow: true,
            message: None,
            updated_input: None,
            updated_permissions: None,
        };
        stream.said.send(Said::Input(allow)).unwrap();
        assert!(until_result(&mut stream).await.contains("src/main.rs"));
        // The work ends, and Claude says so in a turn of its own.
        assert!(until_result(&mut stream).await.contains("The background check finished"));
        stream.said.send(Said::Done).unwrap();
        assert!(until_asked(&mut stream).await.is_none(), "nothing is left: Claude exits");
        tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
    }

    /// A client that closes its side after the turn, as apps before background work were told
    /// about did, still hears Claude's own turn at the work's end before the run ends.
    #[tokio::test]
    async fn a_client_done_after_the_turn_hears_the_work_end() {
        let mut spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(4).0);
        spec.prompt = "background 0.5".into();
        let (first, mut stream) = client(false);
        let (_joins, joined) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, joined));
        assert!(until_result(&mut stream).await.contains("Watching"));
        stream.said.send(Said::Done).unwrap();
        assert!(until_result(&mut stream).await.contains("The background check finished"));
        assert!(until_asked(&mut stream).await.is_none());
        tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
    }

    /// A resumed session whose last process left a command running in the background: Claude Code
    /// tells of its end and gives a `result` for a turn it never took. The client hears of the
    /// command, but of no turn's end until the message's own: a phone would close its side, and
    /// Claude's questions in that turn would be refused at once.
    #[tokio::test]
    async fn a_command_the_last_process_left_ends_no_turn() {
        let mut spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(4).0);
        spec.prompt = "orphaned one".into();
        let (first, mut stream) = client(false);
        let (_joins, joined) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, joined));
        let mut told = Vec::new();
        let asked = loop {
            match next_frame(&mut stream).await {
                Response::PermissionRequest { request_id, .. } => break request_id,
                Response::Claude { event } => told.push(event["subtype"].as_str().unwrap_or_default().to_string()),
                _ => {}
            }
            assert!(!told.iter().any(|kind| kind == "success"), "a turn's end before the message's turn: {told:?}");
        };
        assert!(told.iter().any(|kind| kind == "task_notification"), "the command's end isn't told: {told:?}");
        let allow = RunInput::PermissionDecision {
            request_id: asked,
            allow: true,
            message: None,
            updated_input: None,
            updated_permissions: None,
        };
        stream.said.send(Said::Input(allow)).unwrap();
        assert!(until_result(&mut stream).await.contains("src/main.rs"), "the message's turn ran");
        stream.said.send(Said::Done).unwrap();
        assert!(until_asked(&mut stream).await.is_none());
        tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
    }

    /// A client from before `AttachRun` is lost while Claude asks: nobody will answer, so Claude is
    /// told no at once and the run ends with its turn, as it did before runs could be taken over.
    #[tokio::test]
    async fn a_client_that_cant_come_back_is_not_waited_for() {
        let mut spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(4).0);
        spec.rejoins = false;
        let (first, mut first_stream) = client(false);
        let (_joins, joined) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, joined));
        until_asked(&mut first_stream).await.unwrap();
        first_stream.said.send(Said::Gone).unwrap();
        drop(first_stream);
        tokio::time::timeout(Duration::from_secs(10), task).await.expect("the run went on waiting").unwrap().unwrap();
    }

    /// Claude asks, and a client that doesn't follow the run answers (a notification): Claude
    /// goes on, the client that follows hears it was answered, and the daemon's list of what waits
    /// empties. An answer for what no longer waits is refused.
    #[tokio::test]
    async fn a_decision_heard_elsewhere_answers_and_tells_the_follower() {
        let (news, mut heard) = tokio::sync::broadcast::channel(16);
        let spec = fake_spec(Default::default(), news);
        let asks = spec.asks.clone();
        let (first, mut stream) = client(false);
        let (controls, controlled) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, controlled));
        let asked = until_asked(&mut stream).await.unwrap();
        assert_eq!(
            asks.lock().unwrap().iter().map(|a| a.request_id.clone()).collect::<Vec<_>>(),
            std::slice::from_ref(&asked)
        );
        assert!(matches!(heard.try_recv(), Ok(RunNews::Waiting)), "the daemon hears something waits");

        let decide = |request_id: &str| {
            let (reply, taken) = oneshot::channel();
            let allow = RunInput::PermissionDecision {
                request_id: request_id.into(),
                allow: true,
                message: None,
                updated_input: None,
                updated_permissions: None,
            };
            controls.send(Control::Input(allow, reply)).unwrap();
            taken
        };
        assert_eq!(decide(&asked).await.unwrap(), Ok(()));
        assert!(asks.lock().unwrap().is_empty());
        let resolved = loop {
            if let Response::PermissionResolved { request_id } = next_frame(&mut stream).await {
                break request_id;
            }
        };
        assert_eq!(resolved, asked);
        assert!(until_result(&mut stream).await.contains("src/main.rs"), "the command ran");
        assert!(decide(&asked).await.unwrap().is_err(), "no longer waits");
        stream.said.send(Said::Done).unwrap();
        assert!(until_asked(&mut stream).await.is_none());
        tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
    }

    /// A client's reply reaches Claude in its own terms. One Claude doesn't take for the call, or
    /// leaving it to a window the run doesn't have, is refused, and the call goes on waiting.
    #[tokio::test]
    async fn a_reply_answers_in_claudes_terms() {
        let spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(16).0);
        let (first, mut stream) = client(false);
        let (controls, controlled) = mpsc::unbounded_channel();
        let task = tokio::spawn(run(spec, first, controlled));
        let asked = until_asked(&mut stream).await.unwrap();
        let reply = |reply: Reply| {
            let (done, taken) = oneshot::channel();
            controls.send(Control::Reply(asked.clone(), reply, done)).unwrap();
            taken
        };
        assert!(reply(Reply::Pass).await.unwrap().is_err(), "a run has no window of its own");
        assert!(reply(Reply::Answers { answers: vec![] }).await.unwrap().is_err(), "a command asks no questions");
        assert_eq!(reply(Reply::Allow).await.unwrap(), Ok(()));
        assert!(until_result(&mut stream).await.contains("src/main.rs"), "the command ran");
        stream.said.send(Said::Done).unwrap();
        assert!(until_asked(&mut stream).await.is_none());
        tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
    }

    /// Claude's questions and plan, answered with replies: the answers reach Claude by the
    /// questions' words, and the plan goes on in the mode picked.
    #[tokio::test]
    async fn questions_and_plans_take_replies_of_their_own() {
        for (prompt, reply, said) in [
            (
                "ask",
                Reply::Answers {
                    answers: vec![QuestionReply {
                        question: "Where should the notes go?".into(),
                        picked: vec!["docs/notes.md".into()],
                        text: Some("next to the README".into()),
                    }],
                },
                "docs/notes.md, next to the README",
            ),
            ("plan", Reply::Approve { mode: Some("acceptEdits".into()) }, "in `acceptEdits` mode"),
        ] {
            let mut spec = fake_spec(Default::default(), tokio::sync::broadcast::channel(16).0);
            spec.prompt = prompt.into();
            let (first, mut stream) = client(false);
            let (controls, controlled) = mpsc::unbounded_channel();
            let task = tokio::spawn(run(spec, first, controlled));
            let asked = until_asked(&mut stream).await.unwrap();
            let (done, taken) = oneshot::channel();
            controls.send(Control::Reply(asked, reply, done)).unwrap();
            assert_eq!(taken.await.unwrap(), Ok(()));
            assert!(until_result(&mut stream).await.contains(said), "{prompt}: Claude heard the reply");
            stream.said.send(Said::Done).unwrap();
            assert!(until_asked(&mut stream).await.is_none());
            tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
        }
    }

    /// Claude asks while no client follows the run: the phones hear of it, and the client that
    /// takes the run over is asked. One that takes it over from another leaves that one nothing.
    #[tokio::test]
    async fn what_claude_asks_unfollowed_waits_and_is_told() {
        let (news, mut heard) = tokio::sync::broadcast::channel(4);
        let spec = fake_spec(Default::default(), news);
        let (first, first_stream) = client(false);
        let (joins, joined) = mpsc::unbounded_channel();
        // Lost before Claude has even started: whichever the run hears of first, the stream
        // gone or Claude's question, the question waits.
        first_stream.said.send(Said::Gone).unwrap();
        drop(first_stream);
        let task = tokio::spawn(run(spec, first, joined));
        let ask = loop {
            match tokio::time::timeout(Duration::from_secs(10), heard.recv()).await.unwrap().unwrap() {
                RunNews::Asks { ask, .. } => break ask,
                RunNews::Waiting => {}
                news => panic!("not a question: {news:?}"),
            }
        };
        assert_eq!(ask.tool_name, "Bash");

        let (second, mut second_stream) = client(false);
        joins.send(Control::Join(second)).unwrap();
        assert_eq!(until_asked(&mut second_stream).await, Some(ask.request_id.clone()));
        let (third, mut third_stream) = client(false);
        joins.send(Control::Join(third)).unwrap();
        assert_eq!(until_asked(&mut third_stream).await, Some(ask.request_id.clone()));
        assert!(second_stream.frames.recv().await.is_none(), "the run left the client it had");

        let deny = RunInput::PermissionDecision {
            request_id: ask.request_id,
            allow: false,
            message: None,
            updated_input: None,
            updated_permissions: None,
        };
        third_stream.said.send(Said::Input(deny)).unwrap();
        assert!(until_result(&mut third_stream).await.contains("won't run"), "denied");
        third_stream.said.send(Said::Gone).unwrap();
        // Lost between turns: Claude has nothing left to do.
        tokio::time::timeout(Duration::from_secs(10), task).await.unwrap().unwrap().unwrap();
    }

    #[test]
    fn thinking_and_fast_mode_go_as_settings() {
        assert_eq!(run_settings(Some(true), false).as_deref(), Some(r#"{"alwaysThinkingEnabled":true}"#));
        assert_eq!(run_settings(Some(false), false).as_deref(), Some(r#"{"alwaysThinkingEnabled":false}"#));
        assert_eq!(run_settings(None, true).as_deref(), Some(r#"{"fastMode":true}"#));
        assert_eq!(run_settings(None, false), None);
    }

    #[test]
    fn only_thinking_goes_of_the_partial_events() {
        let start = json!({"type":"stream_event","parent_tool_use_id":null,"session_id":"s","uuid":"u",
            "event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}});
        assert_eq!(
            thought(&start),
            Some(
                json!({"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}})
            )
        );
        let words = json!({"type":"stream_event","parent_tool_use_id":null,
            "event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Сначала лог."}}});
        assert_eq!(thought(&words).unwrap()["event"]["delta"]["thinking"], "Сначала лог.");

        let text = json!({"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Готово"}}});
        let signature = json!({"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"abc"}}});
        let stop = json!({"type":"stream_event","event":{"type":"message_stop"}});
        let agent = json!({"type":"stream_event","parent_tool_use_id":"toolu_1",
            "event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"агент"}}});
        for other in [text, signature, stop, agent] {
            assert_eq!(thought(&other), None, "{other}");
        }
    }

    /// The log shows what came before each `result` and its fields, never Claude's words: a turn
    /// that is no turn tells itself there.
    #[test]
    fn a_turns_end_is_logged_with_what_came_before_it() {
        let mut trail = Trail::default();
        let messages = [
            json!({"type":"system","subtype":"init"}),
            json!({"type":"user","message":{"content":"<task-notification>"}}),
            json!({"type":"stream_event","event":{"type":"message_start"}}),
            json!({"type":"assistant","message":{"content":[]}}),
            json!({"type":"assistant","message":{"content":[]}}),
        ];
        for message in &messages {
            trail.note(message);
        }
        assert_eq!(trail.take(), "system:init user assistant×2");
        assert_eq!(trail.take(), "");

        let result = json!({"type":"result","subtype":"success","is_error":false,"num_turns":0,"duration_ms":4,
            "result":"Сборка прошла","usage":{"input_tokens":3},"session_id":"s","uuid":"u"});
        let logged: Value = serde_json::from_str(&turn_end(&result)).unwrap();
        assert_eq!(logged, json!({"subtype":"success","is_error":false,"num_turns":0,"duration_ms":4}));
    }

    /// Only a notification Claude Code recorded without a turn is left out: a turn Claude takes
    /// on one, one that failed, and a slash command, which calls no model, each end a turn the
    /// client waits on.
    #[test]
    fn only_a_recorded_notification_ends_no_turn() {
        let notification = json!({"kind":"task-notification"});
        let recorded =
            json!({"type":"result","subtype":"success","is_error":false,"num_turns":0,"origin":notification});
        assert!(ends_no_turn(&recorded));
        let taken = json!({"type":"result","subtype":"success","is_error":false,"num_turns":2,"origin":notification});
        let failed = json!({"type":"result","subtype":"success","is_error":true,"num_turns":0,"origin":notification});
        let command = json!({"type":"result","subtype":"success","is_error":false,"num_turns":0});
        for turn in [taken, failed, command] {
            assert!(!ends_no_turn(&turn), "{turn}");
        }
    }

    /// A `result` counts the transcript's lines as the phone numbers them: a line Claude Code is
    /// still writing isn't one yet, and a session with no transcript has no count.
    #[test]
    fn a_result_counts_the_complete_lines() {
        let projects = std::env::temp_dir().join(format!("aeon-lines-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&projects);
        std::fs::create_dir_all(projects.join("-home-x")).unwrap();
        let session = "0e5a9c1e-7f3b-4c2a-9d8e-1a2b3c4d5e6f";
        std::fs::write(projects.join("-home-x").join(format!("{session}.jsonl")), "{}\n{}\n{}\n{\"type\":").unwrap();
        let index = crate::index::Index::default();
        assert_eq!(transcript_lines(&projects, &index, session), Some(3));
        assert_eq!(transcript_lines(&projects, &index, "11111111-2222-3333-4444-555555555555"), None);
        std::fs::remove_dir_all(&projects).unwrap();
    }
}
