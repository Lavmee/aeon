//! `aeond`: lets paired phones watch and drive Claude Code sessions on this Mac
//! over iroh (direct QUIC with hole punching, relay fallback, mDNS on the LAN).

mod agents;
mod changes;
mod claude_files;
mod commands;
mod decisions;
mod desktop;
mod ending;
mod folders;
mod git;
mod held;
mod images;
mod index;
mod light;
mod limits;
mod models;
mod push;
mod run;
mod search;
mod server;
mod sessions;
mod shape;
mod sidebar;
mod status;
mod store;
mod update;
mod uploads;

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use aeon_proto::{ALPN, OLD_ALPN, pair_uri};
use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use iroh::Endpoint;
use iroh::endpoint::presets;
use iroh_mdns_address_lookup::MdnsAddressLookup;

use crate::server::Daemon;
use crate::store::{PAIRING_TTL, Store};

#[derive(Parser)]
#[command(version, about)]
struct Cli {
    /// Where the key, paired devices and pairing token live.
    #[arg(long, global = true, env = "AEON_HOME")]
    home: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Forward a Codex PermissionRequest from the Aeon plugin.
    CodexPermission,
    /// Consult Aeon at a Codex tool or turn boundary.
    CodexControl,
    /// Run the daemon.
    Serve {
        /// Claude Code transcripts (default: ~/.claude/projects).
        #[arg(long)]
        projects_dir: Option<PathBuf>,
        /// The `claude` executable (default: found on PATH or in the usual install places).
        #[arg(long, env = "CLAUDE_BIN")]
        claude_bin: Option<PathBuf>,
        /// Let clients ask for `--permission-mode bypassPermissions`.
        #[arg(long)]
        allow_bypass: bool,
        /// Don't announce or look up peers on the local network.
        #[arg(long)]
        no_mdns: bool,
        /// Name shown on the phone (default: this Mac's name).
        #[arg(long)]
        name: Option<String>,
        /// Exit when stdin closes. The menu bar app holds the other end of a
        /// pipe, so the daemon never outlives it.
        #[arg(long)]
        exit_with_stdin: bool,
        /// Comma-separated harnesses to serve (`cc`, `agy`, `codex`, `dsh`). Overrides `agents.json`.
        #[arg(long, value_delimiter = ',')]
        agents: Option<Vec<String>>,
    },
    /// Enable, disable or list harnesses served by this daemon.
    Agents {
        #[command(subcommand)]
        action: Option<AgentsAction>,
    },
    /// Print a QR code a phone scans to pair. Valid for 10 minutes, once.
    Pair {
        #[arg(long)]
        name: Option<String>,
        /// Print only the pairing URI, no QR code.
        #[arg(long)]
        uri_only: bool,
        /// For the Mac app on this machine, which the menu bar app hands the link to: the device
        /// it pairs is this Mac's own.
        #[arg(long)]
        local: bool,
    },
    /// List paired devices.
    Devices {
        #[arg(long)]
        json: bool,
    },
    /// Remove a paired device by name or endpoint id prefix.
    Revoke { device: String },
    /// Print this daemon's endpoint id.
    Id,
    /// Check for a newer release and install it (once the running daemon is free), or set how
    /// aeond updates itself.
    Update {
        /// Only say whether there is a newer release.
        #[arg(long, conflicts_with = "mode")]
        check: bool,
        /// How aeond updates itself from now on.
        #[arg(long, value_enum)]
        mode: Option<update::Mode>,
    },
}

#[derive(Subcommand)]
enum AgentsAction {
    /// Allow a harness (`cc`, `agy`, `codex`, `dsh`) to be served.
    Enable { agent: String },
    /// Hide a harness (`cc`, `agy`, `codex`, `dsh`) from clients and ignore its sessions.
    Disable { agent: String },
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "aeond=info,iroh=warn,iroh_mdns_address_lookup=warn".into()),
        )
        .with_writer(std::io::stderr)
        // Colours only in a terminal: the menu bar app's log file and systemd's journal keep the
        // escapes as text.
        .with_ansi(std::io::IsTerminal::is_terminal(&std::io::stderr()))
        // When the menu bar app dies, stderr is a closed pipe. By default the
        // subscriber then reports the failed write with eprintln!, which panics.
        .log_internal_errors(false)
        .init();

    let cli = Cli::parse();
    if matches!(cli.command, Command::CodexPermission) {
        agents::codex::hook::forward(cli.home).await;
        return Ok(());
    }
    if matches!(cli.command, Command::CodexControl) {
        agents::codex::hook::control(cli.home).await;
        return Ok(());
    }
    let store = Store::open(cli.home)?;

    match cli.command {
        Command::CodexPermission | Command::CodexControl => unreachable!(),
        Command::Serve {
            projects_dir,
            claude_bin,
            allow_bypass,
            no_mdns,
            name,
            exit_with_stdin,
            agents: allowed_arg,
        } => {
            // One daemon per home: a second one would fight over the same endpoint id.
            let lock = std::fs::File::create(store.home().join("daemon.lock"))?;
            if let Err(std::fs::TryLockError::WouldBlock) = lock.try_lock() {
                eprintln!("aeond is already running for {}", store.home().display());
                std::process::exit(EXIT_ALREADY_RUNNING);
            }
            let allowed_agents = allowed_arg
                .map(|list| list.into_iter().map(|s| agents::canonical(&s)).collect::<Result<BTreeSet<String>>>())
                .transpose()?;
            let policy = Arc::new(agents::Policy::new(store.clone(), allowed_agents));
            let projects_dir = match projects_dir {
                Some(p) => p,
                None => default_projects_dir()?,
            };
            let claude_bin = claude_bin.or_else(find_claude);
            if policy.enabled(agents::claude::ID) && claude_bin.is_none() {
                tracing::warn!(
                    "claude executable not found; Claude Code runs will fail until installed or --claude-bin is passed"
                );
            }
            let mut builder = Endpoint::builder(presets::N0)
                .secret_key(store.secret_key()?)
                .alpns(vec![ALPN.to_vec(), OLD_ALPN.to_vec()]);
            if !no_mdns {
                builder = builder.address_lookup(MdnsAddressLookup::builder());
            }
            let endpoint = builder.bind().await.context("binding iroh endpoint")?;

            let devices = store.devices()?;
            eprintln!("aeond {}", env!("CARGO_PKG_VERSION"));
            eprintln!("  endpoint id : {}", endpoint.id());
            eprintln!(
                "  claude      : {}",
                claude_bin.as_ref().map_or_else(|| "not found".to_string(), |p| p.display().to_string())
            );
            eprintln!("  transcripts : {}", projects_dir.display());
            eprintln!("  home        : {}", store.home().display());
            eprintln!("  paired      : {} device(s)", devices.len());
            if devices.is_empty() {
                eprintln!("  Run `aeond pair` in another terminal to pair a phone.");
            }
            if tokio::time::timeout(Duration::from_secs(10), endpoint.online()).await.is_err() {
                eprintln!("  warning: no relay reachable yet; only direct/LAN connections will work");
            }

            let projects_dir_for_changes = projects_dir.clone();
            let store_home = store.home().to_path_buf();
            let sidebar = Arc::new(sidebar::Sidebar::new(sidebar::Sidebar::default_root()));
            let commands = Arc::new(commands::Commands::load(Some(store.home().join("commands.json"))));
            let models = Arc::new(models::Models::load(Some(store.home().join("models.json"))));
            let host_name = name.unwrap_or_else(|| host_name(store.home()));
            let pusher = store
                .secret_key()
                .and_then(|secret| push::Pusher::new(store.home(), secret))
                .map(Arc::new)
                .inspect_err(|e| tracing::warn!("push notifications off: {e:#}"))
                .ok();
            let route = store.decision_route();
            let desktop = Arc::new(desktop::Desktop::new(route));
            let hosted = Arc::new(agents::hosted::Hosted::load(store.home(), desktop.clone(), policy.clone()));
            let daemon = Arc::new(Daemon {
                store,
                projects_dir,
                claude_bin,
                host_name,
                allow_bypass,
                policy,
                running: Mutex::new(Default::default()),
                connections: Mutex::new(Default::default()),
                next_conn_id: Default::default(),
                desktop,
                hosted,
                index: Default::default(),
                limits: Default::default(),
                changes: changes::Changes::start(&projects_dir_for_changes, sidebar.watched()),
                sidebar,
                commands,
                models,
                claude_files: Arc::new(claude_files::ClaudeFiles::new(
                    projects_dir_for_changes.parent().map(PathBuf::from).unwrap_or_default(),
                    store_home.as_path(),
                )),
                held: Default::default(),
                pusher,
                news: tokio::sync::broadcast::channel(64).0,
                endpoint_id: endpoint.id().to_string(),
            });
            // Where phones' files go; Claude is let read there before the first one comes.
            std::fs::create_dir_all(uploads::dir(daemon.store.home()))?;
            uploads::prune(daemon.store.home());
            // Pushes for decisions waiting while nobody uses the Mac, once a phone asks for them.
            if let Some(pusher) = daemon.pusher.clone() {
                tokio::spawn(push::run(daemon.clone(), pusher));
            }
            // Newer releases, from GitHub, installed while the daemon is free.
            tokio::spawn(update::run(daemon.clone()));
            let bridge = daemon.store.home().join("bridge.sock");
            tokio::spawn({
                let limits = daemon.limits.clone();
                let commands = daemon.commands.clone();
                let desktop = daemon.desktop.clone();
                let bridge = bridge.clone();
                async move {
                    // Without the bridge, phones still work; sessions open at the Mac just aren't reachable.
                    if let Err(e) = desktop::serve(desktop, limits, commands, bridge).await {
                        tracing::error!("desktop bridge stopped: {e:#}");
                    }
                }
            });
            tokio::spawn(agents::codex::run(
                daemon.hosted.clone(),
                daemon.policy.clone(),
                daemon.store.home().to_owned(),
            ));
            let agents_socket = daemon.store.home().join(aeon_proto::host::SOCKET);
            tokio::spawn({
                let hosted = daemon.hosted.clone();
                let path = agents_socket.clone();
                async move {
                    // Without it, other agents' sessions just aren't listed; Claude's still are.
                    if let Err(e) = agents::hosted::serve(hosted, path).await {
                        tracing::error!("agent hosts' socket stopped: {e:#}");
                    }
                }
            });
            let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
            let stdin_closed = async {
                if exit_with_stdin {
                    let mut sink = tokio::io::sink();
                    let _ = tokio::io::copy(&mut tokio::io::stdin(), &mut sink).await;
                } else {
                    std::future::pending::<()>().await;
                }
            };
            tokio::select! {
                _ = server::serve(daemon.clone(), endpoint.clone()) => {}
                _ = status::heartbeat(&daemon, &endpoint) => {}
                _ = tokio::signal::ctrl_c() => tracing::info!("shutting down (SIGINT)"),
                _ = sigterm.recv() => tracing::info!("shutting down (SIGTERM)"),
                // stderr may be a closed pipe now: eprintln! would panic, tracing does not.
                _ = stdin_closed => tracing::info!("shutting down (parent went away)"),
            }
            status::clear(&daemon);
            let _ = std::fs::remove_file(&bridge);
            let _ = std::fs::remove_file(&agents_socket);
            // A graceful close waits for peers to acknowledge; a phone that
            // vanished never does. Don't let that keep the daemon alive.
            if tokio::time::timeout(Duration::from_secs(3), endpoint.close()).await.is_err() {
                tracing::warn!("endpoint did not close in time");
            }
            drop(lock);
            // Runs still in flight hold tasks on the runtime; exit regardless.
            std::process::exit(0);
        }
        Command::Pair { name, uri_only, local } => {
            let id = store.secret_key()?.public();
            let token = store.begin_pairing(local)?;
            let name = name.unwrap_or_else(|| host_name(store.home()));
            let uri = pair_uri(&id.to_string(), &token, &name, std::env::consts::OS);
            if !uri_only {
                print_qr(&uri)?;
                println!("Scan with the app within {} minutes (single use).", PAIRING_TTL.as_secs() / 60);
                println!("The daemon (`aeond serve`) must be running.");
            }
            println!("{uri}");
        }
        Command::Devices { json } => {
            if json {
                println!("{}", serde_json::to_string_pretty(&store.devices()?)?);
                return Ok(());
            }
            for d in store.devices()? {
                println!("{}  {}  paired {}", &d.id[..16.min(d.id.len())], d.name, d.paired_at_ms);
            }
        }
        Command::Revoke { device } => {
            let n = store.revoke(&device)?;
            println!("removed {n} device(s)");
        }
        Command::Id => println!("{}", store.secret_key()?.public()),
        Command::Update { check, mode } => update::command(store.home(), check, mode).await?,
        Command::Agents { action } => match action {
            None => {
                let disabled = store.disabled_agents();
                let mut ids: BTreeSet<String> = agents::KNOWN.iter().map(|s| (*s).to_string()).collect();
                ids.extend(disabled.iter().cloned());
                if let Ok(entries) = std::fs::read_dir(store.home().join("hosts")) {
                    for entry in entries.flatten() {
                        if entry.path().extension().is_some_and(|e| e == "json")
                            && let Some(stem) = entry.path().file_stem().and_then(|s| s.to_str())
                        {
                            ids.insert(stem.to_string());
                        }
                    }
                }
                for id in ids {
                    let state = if disabled.contains(&id) { "disabled" } else { "enabled" };
                    println!("{id}  {state}");
                }
            }
            Some(AgentsAction::Enable { agent }) => {
                let id = agents::canonical(&agent)?;
                store.set_agent_enabled(&id, true)?;
                println!("{id}  enabled");
            }
            Some(AgentsAction::Disable { agent }) => {
                let id = agents::canonical(&agent)?;
                store.set_agent_enabled(&id, false)?;
                println!("{id}  disabled");
            }
        },
    }
    Ok(())
}

fn print_qr(data: &str) -> Result<()> {
    use qrcode::render::unicode::Dense1x2;
    let code = qrcode::QrCode::new(data.as_bytes())?;
    let image =
        code.render::<Dense1x2>().dark_color(Dense1x2::Light).light_color(Dense1x2::Dark).quiet_zone(true).build();
    println!("{image}");
    Ok(())
}

/// Exit code when another daemon already holds the lock.
const EXIT_ALREADY_RUNNING: i32 = 75;

/// The name kept in the home (`name`, written when installing on a server, whose host name is
/// often a provider's serial), else the one from System Settings › General › Sharing on a Mac,
/// else the host name.
fn host_name(home: &std::path::Path) -> String {
    if let Ok(kept) = std::fs::read_to_string(home.join("name"))
        && !kept.trim().is_empty()
    {
        return kept.trim().to_string();
    }
    if cfg!(target_os = "macos")
        && let Ok(out) = std::process::Command::new("/usr/sbin/scutil").args(["--get", "ComputerName"]).output()
        && out.status.success()
    {
        let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if !name.is_empty() {
            return name;
        }
    }
    gethostname::gethostname().to_string_lossy().trim_end_matches(".local").to_string()
}

fn default_projects_dir() -> Result<PathBuf> {
    if let Some(dir) = std::env::var_os("CLAUDE_CONFIG_DIR") {
        return Ok(PathBuf::from(dir).join("projects"));
    }
    Ok(dirs::home_dir().context("no home dir")?.join(".claude").join("projects"))
}

/// PATH first, then the native installer's places, then the copy bundled
/// with the Claude desktop app.
fn find_claude() -> Option<PathBuf> {
    let on_path = std::env::var_os("PATH")
        .into_iter()
        .flat_map(|p| std::env::split_paths(&p).collect::<Vec<_>>())
        .map(|dir| dir.join("claude"));
    let home = dirs::home_dir()?;
    let usual = [home.join(".local/bin/claude"), home.join(".claude/local/claude")];
    if let Some(found) = on_path.chain(usual).find(|p| is_executable(p)) {
        return Some(found);
    }
    // ~/Library/Application Support/Claude/claude-code/<version>/<hash>/claude.app/Contents/MacOS/claude
    let bundled = home.join("Library/Application Support/Claude/claude-code");
    let mut candidates: Vec<PathBuf> = std::fs::read_dir(bundled)
        .ok()?
        .flatten()
        .flat_map(|v| std::fs::read_dir(v.path()).into_iter().flatten().flatten())
        .map(|h| h.path().join("claude.app/Contents/MacOS/claude"))
        .filter(|p| is_executable(p))
        .collect();
    candidates.sort_by_key(|p| std::fs::metadata(p).and_then(|m| m.modified()).ok());
    candidates.pop()
}

fn is_executable(p: &std::path::Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(p).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}
