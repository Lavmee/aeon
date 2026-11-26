//! Runs the Claude Code CLI headless and bridges it to one client stream.
//!
//! The CLI speaks the same stdin/stdout protocol the Agent SDKs use:
//! `--input-format stream-json --output-format stream-json`, and with
//! `--permission-prompt-tool stdio` it asks for tool permission with
//! `control_request{subtype:"can_use_tool"}` and waits for a `control_response`.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::process::Stdio;

use anyhow::{Context, Result, bail};
use cc_remote_proto::{FrameReader, Response, RunInput, write_frame};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::process::{ChildStdin, Command};

pub const PERMISSION_MODES: &[&str] = &["default", "manual", "acceptEdits", "auto", "plan", "dontAsk", "bypassPermissions"];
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
    /// Hears the session's id each time a turn ends, for a push to say so.
    pub turns: tokio::sync::broadcast::Sender<String>,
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
    /// Phones' messages that wait for the turn to end.
    pub held: std::sync::Arc<crate::held::Held>,
}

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

/// A partial event as the phone takes it: the start of a thinking block of the main thread, or
/// more of its words. `None` for every other partial event: text, tool input, a subagent's.
fn thought(msg: &Value) -> Option<Value> {
    if msg.get("parent_tool_use_id").is_some_and(|parent| !parent.is_null()) {
        return None;
    }
    let event = msg.get("event")?;
    let wanted = match event.get("type").and_then(Value::as_str)? {
        "content_block_start" => event.pointer("/content_block/type").and_then(Value::as_str) == Some("thinking"),
        "content_block_delta" => event.pointer("/delta/type").and_then(Value::as_str) == Some("thinking_delta"),
        _ => false,
    };
    if !wanted {
        return None;
    }
    let mut event = event.clone();
    // The start carries an empty signature; only the words matter.
    if let Some(block) = event.get_mut("content_block").and_then(Value::as_object_mut) {
        block.remove("signature");
    }
    Some(json!({ "type": "stream_event", "event": event }))
}

pub fn validate_model(model: &str) -> Result<()> {
    if model.is_empty() || model.len() > 80 || !model.chars().all(|c| c.is_ascii_alphanumeric() || "-_.[]:".contains(c)) {
        bail!("invalid model name");
    }
    Ok(())
}

/// Runs until the CLI exits. The CLI exits after the client closes its side of
/// the stream (stdin is then closed) and the current turn has finished.
pub async fn run<R, W>(spec: RunSpec, input: &mut FrameReader<R>, out: &mut W) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut cmd = Command::new(&spec.claude_bin);
    cmd.args([
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        // Claude's thinking as it comes, for the phone to show a line of it; the other partial
        // events are dropped here (see `thought`).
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
        // The cc-remote mod stays out of runs this daemon drives itself.
        .env("CC_REMOTE_DAEMON_RUN", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = cmd
        .spawn()
        .with_context(|| format!("starting {}", spec.claude_bin.display()))?;
    tracing::info!(session = %spec.session_id, cwd = %spec.cwd.display(), new = spec.new_session, "claude started");

    let mut stdin = child.stdin.take();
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

    let mut next_req = 0u64;
    let mut req_id = || {
        next_req += 1;
        format!("ccr_{next_req}")
    };
    write_line(&mut stdin, &json!({"type":"control_request","request_id": req_id(),"request":{"subtype":"initialize","hooks":null}})).await;
    write_line(&mut stdin, &user_message(&spec.prompt)).await;

    // Permission requests waiting for the client, with the tool input the CLI sent.
    let mut pending: HashMap<String, Value> = HashMap::new();
    let mut client_open = true;
    let mut client_reading = true;
    // A turn runs: the prompt above began one. Messages that come meanwhile wait in `held`.
    let mut in_turn = true;
    // The client is gone but messages still wait: stdin closes once they have gone.
    let mut draining = false;

    loop {
        tokio::select! {
            msg = stdout.next::<Value>() => {
                let msg = match msg {
                    Ok(Some(msg)) => msg,
                    Ok(None) => break,
                    Err(e) => { tracing::warn!("unreadable CLI output: {e:#}"); continue; }
                };
                let ends_turn = msg.get("type").and_then(Value::as_str) == Some("result");
                let reply = match msg.get("type").and_then(Value::as_str) {
                    Some("control_request") => {
                        let id = msg.get("request_id").and_then(Value::as_str).unwrap_or_default().to_string();
                        let req = msg.get("request").cloned().unwrap_or(Value::Null);
                        if req.get("subtype").and_then(Value::as_str) == Some("can_use_tool") {
                            // Nobody to answer once the client stopped sending.
                            if client_reading && client_open {
                                pending.insert(id.clone(), req.get("input").cloned().unwrap_or_else(|| json!({})));
                                Some(permission_request(id, &req))
                            } else {
                                write_line(&mut stdin, &deny(&id, "The remote client disconnected.")).await;
                                None
                            }
                        } else {
                            let sub = req.get("subtype").and_then(Value::as_str).unwrap_or("?");
                            write_line(&mut stdin, &json!({"type":"control_response","response":{"subtype":"error","request_id": id,"error": format!("cc-remoted does not handle {sub}")}})).await;
                            None
                        }
                    }
                    // The answer to `initialize` lists the slash commands this folder has, and
                    // the models.
                    Some("control_response") => {
                        spec.commands.observe_run(&spec.cwd.to_string_lossy(), &msg);
                        spec.models.observe_run(&msg);
                        None
                    }
                    Some("system") if msg.get("subtype").and_then(Value::as_str) == Some("commands_changed") => {
                        spec.commands.observe_run(&spec.cwd.to_string_lossy(), &msg);
                        None
                    }
                    Some("rate_limit_event") => {
                        spec.limits.observe_run_event(&msg);
                        Some(Response::Claude { event: msg })
                    }
                    // Of the partial events, Claude's thinking alone: the rest is in the messages.
                    Some("stream_event") => thought(&msg).map(|event| Response::Claude { event }),
                    Some("control_cancel_request") => {
                        if let Some(id) = msg.get("request_id").and_then(Value::as_str) {
                            pending.remove(id);
                        }
                        Some(Response::Claude { event: msg })
                    }
                    _ => {
                        if msg.get("type").and_then(Value::as_str) == Some("result") {
                            // Nobody listening is fine.
                            let _ = spec.turns.send(spec.session_id.clone());
                        }
                        // What the phone draws, without the pictures' bytes.
                        let mut msg = msg;
                        crate::light::lighten(&mut msg);
                        Some(Response::Claude { event: msg })
                    }
                };
                if ends_turn {
                    in_turn = false;
                    // The next message that waited, a turn of its own: Claude has it before the
                    // phone hears the turn ended, so taking it back from now on fails.
                    if let Some(text) = spec.held.pop(&spec.session_id) {
                        write_line(&mut stdin, &user_message(&text)).await;
                        in_turn = true;
                    } else if draining {
                        stdin = None;
                    }
                }
                if let Some(reply) = reply
                    && client_reading
                    && write_frame(out, &reply).await.is_err()
                {
                    client_reading = false;
                    client_open = false;
                    deny_pending(&mut stdin, &mut pending).await;
                    draining = !spec.held.is_empty(&spec.session_id);
                    if !draining {
                        stdin = None;
                    }
                }
            }
            input_frame = input.next::<RunInput>(), if client_open => {
                match input_frame {
                    Ok(Some(RunInput::PermissionDecision { request_id, allow, message, updated_input, updated_permissions })) => {
                        let Some(original_input) = pending.remove(&request_id) else {
                            tracing::warn!(%request_id, "decision for unknown permission request");
                            continue;
                        };
                        let reply = if allow {
                            let mut response = json!({"behavior":"allow","updatedInput": updated_input.unwrap_or(original_input)});
                            if let Some(updates) = updated_permissions {
                                response["updatedPermissions"] = updates;
                            }
                            json!({"type":"control_response","response":{"subtype":"success","request_id": request_id,"response": response}})
                        } else {
                            deny(&request_id, message.as_deref().unwrap_or("Denied from the remote client."))
                        };
                        write_line(&mut stdin, &reply).await;
                    }
                    Ok(Some(RunInput::Message { text, id })) => {
                        if in_turn {
                            spec.held.push(&spec.session_id, id.unwrap_or_else(&mut req_id), text);
                        } else {
                            write_line(&mut stdin, &user_message(&text)).await;
                            in_turn = true;
                        }
                    }
                    Ok(Some(RunInput::Interrupt)) => {
                        write_line(&mut stdin, &json!({"type":"control_request","request_id": req_id(),"request":{"subtype":"interrupt"}})).await;
                    }
                    Ok(None) | Err(_) => {
                        // The client is done sending: let the current turn finish, and those of
                        // the messages that still wait, then exit.
                        client_open = false;
                        deny_pending(&mut stdin, &mut pending).await;
                        draining = !spec.held.is_empty(&spec.session_id);
                        if !draining {
                            stdin = None;
                        }
                    }
                }
            }
        }
    }

    spec.held.clear(&spec.session_id);
    let status = child.wait().await?;
    let stderr_tail = stderr_tail.await.unwrap_or_default();
    tracing::info!(session = %spec.session_id, ?status, "claude exited");
    if !status.success() && !stderr_tail.is_empty() {
        let _ = write_frame(out, &Response::Error { message: stderr_tail }).await;
    }
    let _ = write_frame(out, &Response::RunFinished { session_id: Some(spec.session_id), exit_code: status.code() }).await;
    Ok(())
}

/// Denies the permissions that wait for a client gone.
async fn deny_pending(stdin: &mut Option<ChildStdin>, pending: &mut HashMap<String, Value>) {
    for id in pending.drain().map(|(id, _)| id).collect::<Vec<_>>() {
        write_line(stdin, &deny(&id, "The remote client disconnected.")).await;
    }
}

fn permission_request(request_id: String, req: &Value) -> Response {
    let s = |k: &str| req.get(k).and_then(Value::as_str).map(str::to_string);
    Response::PermissionRequest {
        request_id,
        tool_name: s("tool_name").unwrap_or_default(),
        input: req.get("input").cloned().unwrap_or(Value::Null),
        tool_use_id: s("tool_use_id"),
        description: s("description").or_else(|| s("title")).or_else(|| s("decision_reason")),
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

    /// A run of the fake Claude: a message that comes during a turn waits for it to end and goes
    /// as a turn of its own; one taken back meanwhile never reaches Claude.
    #[tokio::test]
    async fn messages_during_a_turn_wait_for_it_and_can_be_taken_back() {
        let fake = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../scripts/fake-claude.py");
        let held = std::sync::Arc::new(crate::held::Held::default());
        let session = crate::server::new_uuid().unwrap();
        let spec = RunSpec {
            claude_bin: fake,
            cwd: std::env::temp_dir(),
            read_dirs: Vec::new(),
            limits: Default::default(),
            commands: std::sync::Arc::new(crate::commands::Commands::load(None)),
            models: std::sync::Arc::new(crate::models::Models::load(None)),
            turns: tokio::sync::broadcast::channel(4).0,
            session_id: session.clone(),
            new_session: true,
            prompt: "one".into(),
            permission_mode: None,
            model: None,
            thinking: None,
            effort: None,
            fast: false,
            held: held.clone(),
        };
        let (mut to_run, run_in) = tokio::io::duplex(1 << 16);
        let (mut run_out, from_run) = tokio::io::duplex(1 << 16);
        let task = tokio::spawn(async move {
            let mut input = FrameReader::new(run_in);
            run(spec, &mut input, &mut run_out).await
        });
        let mut replies = FrameReader::new(from_run);
        let mut said = Vec::new();
        // Answers each permission and notes what Claude said, until a turn's result.
        async fn turn(replies: &mut FrameReader<tokio::io::DuplexStream>, to_run: &mut tokio::io::DuplexStream,
                      said: &mut Vec<String>, before_answer: impl AsyncFnOnce(&mut tokio::io::DuplexStream)) {
            let mut before_answer = Some(before_answer);
            loop {
                match replies.next::<Response>().await.unwrap().unwrap() {
                    Response::PermissionRequest { request_id, .. } => {
                        if let Some(first) = before_answer.take() {
                            first(to_run).await;
                        }
                        let allow = RunInput::PermissionDecision { request_id, allow: true, message: None, updated_input: None, updated_permissions: None };
                        write_frame(to_run, &allow).await.unwrap();
                    }
                    Response::Claude { event } if event["type"] == "assistant" => said.push(event.to_string()),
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
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            assert!(held.withdraw(&session, "m3"));
        })
        .await;
        assert!(!held.withdraw(&session, "m2"), "it went once the turn ended");
        turn(&mut replies, &mut to_run, &mut said, async |_: &mut tokio::io::DuplexStream| {}).await;
        // The client goes: nothing waits, so the run ends.
        drop(to_run);
        task.await.unwrap().unwrap();
        let text = said.join("\n");
        assert!(text.contains("«one»") && text.contains("«two»"), "{text}");
        assert!(!text.contains("«three»"), "taken back: {text}");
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
            Some(json!({"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}}))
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
}
