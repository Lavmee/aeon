//! Codex App Server's JSON-RPC over stdio or a Unix socket. A request can be interleaved with
//! notifications and requests in the opposite direction, including ones with the same id.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

use aeon_proto::{FrameReader, write_frame};
use anyhow::{Context, Result, bail, ensure};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::net::UnixStream;
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio_websockets::{ClientBuilder, Limits, Message, WebSocketStream};

fn executable() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("AEON_CODEX_BIN") {
        return Some(path.into());
    }
    let path = std::env::var_os("PATH").unwrap_or_default();
    let home = dirs::home_dir()?;
    let usual = [
        home.join(".local/bin/codex"),
        PathBuf::from("/opt/homebrew/bin/codex"),
        PathBuf::from("/usr/local/bin/codex"),
        PathBuf::from("/Applications/Codex.app/Contents/Resources/codex"),
        PathBuf::from("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"),
    ];
    std::env::split_paths(&path)
        .map(|dir| dir.join("codex"))
        .chain(usual)
        .find(|p| p.is_absolute() && crate::is_executable(p))
}

pub fn home() -> Option<PathBuf> {
    std::env::var_os("CODEX_HOME").map(PathBuf::from).or_else(|| dirs::home_dir().map(|p| p.join(".codex")))
}

pub fn socket() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("AEON_CODEX_SOCKET") {
        let path = PathBuf::from(path);
        return Some(path.canonicalize().unwrap_or(path));
    }
    let home = home()?;
    let path = home.join("app-server-control/app-server-control.sock");
    // Codex publishes a symlink to a short, per-user socket on macOS. The logical
    // path can exceed sockaddr_un's limit or contain spaces escaped by Desktop.
    path.canonicalize().ok()
}

enum Transport {
    Private { _child: Child, input: ChildStdin, output: FrameReader<ChildStdout> },
    Shared(WebSocketStream<UnixStream>),
}

impl Transport {
    async fn read(&mut self) -> Result<Value> {
        match self {
            Self::Private { output, .. } => output.next().await?.context("Codex disconnected"),
            Self::Shared(stream) => loop {
                let msg = stream.next().await.context("Codex disconnected")??;
                ensure!(!msg.is_close(), "Codex disconnected");
                if let Some(text) = msg.as_text() {
                    return Ok(serde_json::from_str(text)?);
                }
            },
        }
    }
}

pub struct Rpc {
    transport: Transport,
    pending: VecDeque<Value>,
    next_id: u64,
}

impl Rpc {
    pub fn shared(&self) -> bool {
        matches!(self.transport, Transport::Shared(_))
    }

    pub async fn open(socket: Option<PathBuf>) -> Result<(Self, String)> {
        if let Some(path) = socket {
            let stream = UnixStream::connect(path).await?;
            ensure!(stream.peer_cred()?.uid() == rustix::process::geteuid().as_raw(), "Codex belongs to another user");
            let client = ClientBuilder::new()
                .uri("ws://localhost/")?
                .limits(Limits::default().max_payload_len(Some(aeon_proto::MAX_FRAME_BYTES)));
            let (stream, _) = tokio::time::timeout(Duration::from_secs(5), client.connect_on(stream)).await??;
            return Self::initialize(Transport::Shared(stream)).await;
        }
        let mut command = Command::new(executable().context("Codex CLI not found")?);
        command.arg("app-server").current_dir(dirs::home_dir().context("no home directory")?);
        Self::spawn(command).await
    }

    pub(super) async fn spawn(mut command: Command) -> Result<(Self, String)> {
        let mut child =
            command.kill_on_drop(true).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
        Self::initialize(Transport::Private {
            input: child.stdin.take().unwrap(),
            output: FrameReader::new(child.stdout.take().unwrap()),
            _child: child,
        })
        .await
    }

    async fn initialize(transport: Transport) -> Result<(Self, String)> {
        let mut rpc = Self { transport, pending: VecDeque::new(), next_id: 0 };
        let hello = rpc
            .call(
                "initialize",
                json!({
                    "clientInfo":{"name":"aeon","title":"Aeon","version":env!("CARGO_PKG_VERSION")},
                    "capabilities":{"experimentalApi":true}
                }),
            )
            .await?;
        rpc.send(json!({"method":"initialized"})).await?;
        Ok((rpc, super::string(&hello["userAgent"]).unwrap_or_default()))
    }

    pub async fn send(&mut self, message: Value) -> Result<()> {
        match &mut self.transport {
            Transport::Private { input, .. } => write_frame(input, &message).await,
            Transport::Shared(stream) => Ok(stream.send(Message::text(serde_json::to_string(&message)?)).await?),
        }
    }

    pub async fn next(&mut self) -> Result<Value> {
        if let Some(message) = self.pending.pop_front() {
            return Ok(message);
        }
        self.transport.read().await
    }

    pub async fn call(&mut self, method: &str, params: Value) -> Result<Value> {
        self.next_id += 1;
        let id = self.next_id;
        tokio::time::timeout(Duration::from_secs(15), async {
            self.send(json!({"method":method,"params":params,"id":id})).await?;
            loop {
                let mut message = self.transport.read().await?;
                if message.get("method").is_some() {
                    // Outputs arrive in full with item/completed. Deltas can be numerous
                    // during a paginated history read and need no space in the queue.
                    if !message["method"].as_str().is_some_and(|name| name.ends_with("/delta")) {
                        self.pending.push_back(message);
                    }
                } else if message["id"] == id {
                    if let Some(error) = message["error"]["message"].as_str() {
                        bail!("Codex: {error}");
                    }
                    return Ok(message["result"].take());
                }
            }
        })
        .await
        .with_context(|| format!("Codex timed out on {method}"))?
    }

    /// All pages in server order. Cursors are opaque, even for a local server.
    pub async fn pages(&mut self, method: &str, mut params: Value) -> Result<Vec<Value>> {
        let mut data = vec![];
        loop {
            let mut page = self.call(method, params.clone()).await?;
            data.append(page["data"].as_array_mut().context("missing Codex page")?);
            let Some(cursor) = page["nextCursor"].as_str() else { break };
            ensure!(params["cursor"] != cursor, "repeated Codex cursor");
            params["cursor"] = json!(cursor);
        }
        Ok(data)
    }
}
