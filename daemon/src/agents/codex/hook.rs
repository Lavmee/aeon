//! A private Desktop consults Aeon before approvals, around tool calls and at turn end.
//! Silence leaves control with Codex. Each invocation holds one socket for one event.

use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use aeon_proto::decision::{Ask, AskKind, Offer, Reply};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixListener;
use tokio::sync::mpsc;
use tokio::time::timeout;

use super::*;
use crate::desktop::PermissionAsk;

const SOCKET: &str = "codex.sock";
const MAX_INPUT: u64 = 64 * 1024;
const WAIT: Duration = Duration::from_secs(60);

fn same_user(stream: &UnixStream) -> bool {
    stream.peer_cred().is_ok_and(|peer| peer.uid() == rustix::process::geteuid().as_raw())
}

/// The plugin runs this subcommand even when Aeon is absent or Codex is disabled.
/// Do not open the store or create a home just to check whether anyone is listening.
pub(crate) async fn forward(home: Option<PathBuf>) {
    let Some(home) = home.or_else(|| dirs::config_dir().map(|dir| dir.join("aeond"))) else { return };
    let mut input = Vec::new();
    if tokio::io::stdin().take(MAX_INPUT + 1).read_to_end(&mut input).await.is_err() || input.len() as u64 > MAX_INPUT {
        return;
    }
    if let Ok(Ok(behavior)) = timeout(WAIT + Duration::from_secs(5), request(&home, &input)).await {
        let output =
            json!({"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":behavior}}});
        println!("{output}");
    }
}

async fn request(home: &Path, input: &[u8]) -> Result<&'static str> {
    let mut stream = UnixStream::connect(home.join(SOCKET)).await?;
    ensure!(same_user(&stream), "unexpected Codex bridge owner");
    let value: Value = serde_json::from_slice(input)?;
    write_frame(&mut stream, &value).await?;
    match stream.read_u8().await? {
        b'+' => Ok("allow"),
        b'-' => Ok("deny"),
        _ => bail!("unknown Codex decision"),
    }
}

/// Tool arguments, results and the last assistant message can be large and private.
/// Only forward the identity of the turn and the event that just fired.
#[derive(serde::Deserialize, serde::Serialize)]
struct Boundary {
    session_id: String,
    turn_id: String,
    hook_event_name: String,
}

pub(crate) async fn control(home: Option<PathBuf>) {
    let Some(home) = home.or_else(|| dirs::config_dir().map(|dir| dir.join("aeond"))) else { return };
    let Ok(input) = serde_json::from_reader::<_, Boundary>(std::io::BufReader::new(std::io::stdin())) else { return };
    let response = async {
        let mut stream = UnixStream::connect(home.join(SOCKET)).await?;
        ensure!(same_user(&stream), "unexpected Codex bridge owner");
        write_frame(&mut stream, &input).await?;
        FrameReader::new(stream).next::<Value>().await
    };
    if let Ok(Ok(Some(output))) = timeout(Duration::from_secs(9), response).await {
        println!("{output}");
    }
}

pub(super) struct Request {
    stream: UnixStream,
    input: Value,
}

pub(super) fn listen(home: &Path) -> mpsc::Receiver<Request> {
    let (tx, rx) = mpsc::channel(16);
    let path = home.join(SOCKET);
    // The daemon holds the home lock. A previous adapter may have left the file behind.
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).and_then(|listener| {
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
        Ok(listener)
    });
    tokio::spawn(async move {
        let listener = match listener {
            Ok(listener) => listener,
            Err(e) => {
                tracing::warn!("Codex permission hook unavailable: {e}");
                return;
            }
        };
        loop {
            let Ok((mut stream, _)) = (tokio::select! {
                _ = tx.closed() => return,
                incoming = listener.accept() => incoming,
            }) else {
                return;
            };
            if !same_user(&stream) {
                continue;
            }
            let mut reader = FrameReader::new((&mut stream).take(MAX_INPUT + 1));
            if let Ok(Ok(Some(input))) = timeout(Duration::from_secs(1), reader.next::<Value>()).await {
                let _ = tx.try_send(Request { stream, input });
            }
        }
    });
    rx
}

impl Host {
    pub(super) async fn on_hook(&mut self, request: Request) {
        let Request { mut stream, input } = request;
        if input["hook_event_name"] != "PermissionRequest" {
            if let Ok(event) = serde_json::from_value::<Boundary>(input) {
                self.boundary(stream, &event.session_id, &event.turn_id, &event.hook_event_name).await;
            }
            return;
        }
        if input["tool_name"] != "Bash" {
            return;
        }
        // A future hook that asks for more than this command needs its own review UI.
        let Some(args) = input["tool_input"].as_object() else { return };
        if args.keys().any(|key| !matches!(key.as_str(), "command" | "description")) {
            return;
        }
        let (Some(id), Some(turn), Some(command), Some(cwd)) = (
            string(&input["session_id"]),
            string(&input["turn_id"]),
            string(&input["tool_input"]["command"]),
            string(&input["cwd"]),
        ) else {
            return;
        };
        // Our own turns and those on a shared server already get an App Server request.
        // The writer may have started a turn since the last poll, or finished this one.
        if !self.sessions.contains_key(&id) {
            let _ = self.list(false, None).await;
        }
        if self.sync_external(&id).await.is_err()
            || self.sessions[&id].external_turn.as_ref() != Some(&turn)
            || self.hosted.agent_of(&id).as_deref() != Some(ID)
        {
            return;
        }
        if self.sessions[&id].info.state.hook_control == Some(aeon_proto::HookControl::Stopping) {
            let _ = stream.write_u8(b'-').await;
            return;
        }
        let reason = string(&input["tool_input"]["description"]);
        let item = json!({"type":"commandExecution","command":command,"reason":reason,"arguments":{"cwd":cwd}});
        let Some(tool) = timeline::tool(&item) else { return };
        let Ok(nonce) = crate::server::new_uuid() else { return };
        let request_id = format!("codex:hook:{nonce}");
        let ask = PermissionAsk {
            request_id: request_id.clone(),
            tool_name: tool.name.clone(),
            input: json!({"command":command,"cwd":cwd,"reason":reason}),
            tool_use_id: None,
            description: reason,
            parent_call: None,
            asked_at_ms: now_ms(),
            tool,
            ask: Ask { kind: AskKind::Permission, offers: vec![Offer::Allow, Offer::Deny { note: false }] },
        };
        let desktop = self.hosted.desktop.clone();
        let Some(answer) = desktop.hold(&id, ask, false) else { return };
        tokio::spawn(async move {
            // Closing the hook (for example by stopping the turn) withdraws the card.
            let byte = tokio::select! {
                _ = stream.read_u8() => None,
                reply = timeout(WAIT, answer) => match reply {
                    Ok(Ok(Reply::Allow)) => Some(b'+'),
                    Ok(Ok(Reply::Deny { .. })) => Some(b'-'),
                    _ => None,
                },
            };
            desktop.settled(&id, &request_id);
            if let Some(byte) = byte {
                let _ = stream.write_u8(byte).await;
            }
        });
    }
}
