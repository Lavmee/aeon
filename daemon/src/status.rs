//! `status.json` in the daemon's home: a snapshot the menu bar app reads.
//! Rewritten every [`HEARTBEAT`]; removed on clean shutdown. A file whose
//! `updated_at_ms` is older than a few heartbeats means the daemon is gone.

use std::time::Duration;

use iroh::{Endpoint, Watcher};
use serde::Serialize;

use crate::server::Daemon;
use crate::store::{now_ms, write_snapshot};

pub const HEARTBEAT: Duration = Duration::from_secs(2);

#[derive(Serialize)]
struct Status {
    pid: u32,
    version: &'static str,
    endpoint_id: String,
    host_name: String,
    /// Connected to a home relay, so reachable from outside the LAN.
    online: bool,
    relay_url: Option<String>,
    claude_bin: String,
    pairing_open: bool,
    devices: Vec<DeviceStatus>,
    running: Vec<RunStatus>,
    /// Sessions open in Claude Code on this Mac with the aeon mod loaded.
    desktop: Vec<DesktopStatus>,
    /// Enabled hosted agents the daemon has heard from (Antigravity, DeepSeek Harness, etc.).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    agents: Vec<HostedAgentStatus>,
    /// The local socket after the Codex handshake. Desktop can join that same server.
    #[serde(skip_serializing_if = "Option::is_none")]
    codex_socket: Option<std::path::PathBuf>,
    /// How the daemon updates itself, and a newer release.
    update: crate::update::Report,
    /// Harnesses currently disabled by `agents.json` or `--agents`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    disabled_agents: Vec<String>,
    updated_at_ms: u64,
}

#[derive(Serialize)]
struct DeviceStatus {
    id: String,
    name: String,
    paired_at_ms: u64,
    connected: bool,
    /// What its app said it is (`mac`); none for a phone.
    #[serde(skip_serializing_if = "Option::is_none")]
    kind: Option<String>,
    /// The Mac app on this machine.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    local: bool,
}

#[derive(Serialize)]
struct RunStatus {
    session_id: String,
    cwd: String,
    device: String,
    started_at_ms: u64,
}

#[derive(Serialize)]
struct DesktopStatus {
    session_id: String,
    surface: Option<String>,
    busy: bool,
}

#[derive(Serialize)]
struct HostedAgentStatus {
    id: String,
    connected: bool,
    sessions: usize,
    busy: usize,
}

pub async fn heartbeat(daemon: &Daemon, endpoint: &Endpoint) {
    let mut relay = endpoint.home_relay_status();
    let mut last_policy = daemon.policy.fingerprint();
    let mut tick = tokio::time::interval(HEARTBEAT);
    loop {
        tick.tick().await;
        daemon.drop_revoked();
        let now_policy = daemon.policy.fingerprint();
        if now_policy != last_policy {
            last_policy = now_policy;
            daemon.hosted.sync_policy();
        }
        if let Err(e) = write(daemon, endpoint, relay.get()) {
            tracing::warn!("writing status.json: {e:#}");
        }
    }
}

fn write(daemon: &Daemon, endpoint: &Endpoint, relays: Vec<iroh::endpoint::RelayStatus>) -> anyhow::Result<()> {
    let connected: Vec<String> = daemon.connections.lock().unwrap().keys().map(|k| k.to_string()).collect();
    let devices = daemon.store.devices()?;
    let name_of = |id: &str| devices.iter().find(|d| d.id == id).map(|d| d.name.clone()).unwrap_or_default();
    let running = daemon
        .running
        .lock()
        .unwrap()
        .iter()
        .map(|(id, info)| RunStatus {
            session_id: id.clone(),
            cwd: info.cwd.display().to_string(),
            device: name_of(&info.peer.to_string()),
            started_at_ms: info.started_at_ms,
        })
        .collect();
    let home_relay = relays.iter().find(|r| r.is_connected());
    let presences = daemon.desktop.presences();
    let agents = daemon
        .hosted
        .status_snapshot(&presences)
        .into_iter()
        .map(|(id, connected, sessions, busy)| HostedAgentStatus { id, connected, sessions, busy })
        .collect();
    let status = Status {
        codex_socket: daemon.hosted.codex_socket(),
        pid: std::process::id(),
        version: env!("CARGO_PKG_VERSION"),
        endpoint_id: endpoint.id().to_string(),
        host_name: daemon.host_name.clone(),
        online: home_relay.is_some(),
        relay_url: home_relay.map(|r| r.url().to_string()),
        claude_bin: daemon.claude_bin.as_ref().map_or_else(String::new, |p| p.display().to_string()),
        pairing_open: daemon.store.pairing_open(),
        devices: devices
            .iter()
            .map(|d| DeviceStatus {
                id: d.id.clone(),
                name: d.name.clone(),
                paired_at_ms: d.paired_at_ms,
                connected: connected.contains(&d.id),
                kind: d.kind.clone(),
                local: d.local,
            })
            .collect(),
        running,
        desktop: presences
            .into_iter()
            // Another agent's sessions, open in its own window, aren't Claude Code's.
            .filter(|(session_id, _)| {
                daemon.policy.enabled(crate::agents::claude::ID) && !daemon.hosted.knows(session_id)
            })
            .map(|(session_id, p)| DesktopStatus { session_id, surface: p.surface, busy: p.busy })
            .collect(),
        agents,
        update: crate::update::report(daemon.store.home()),
        disabled_agents: daemon.policy.disabled(),
        updated_at_ms: now_ms(),
    };
    write_snapshot(&daemon.store.home().join("status.json"), &serde_json::to_vec(&status)?)
}

pub fn clear(daemon: &Daemon) {
    let _ = std::fs::remove_file(daemon.store.home().join("status.json"));
}
