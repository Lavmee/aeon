//! `aeon`: a terminal stand-in for the phone app, for testing `aeond`.

use std::io::Write;
use std::path::PathBuf;

use aeon_proto::decision::{Ask, Offer, Reply};
use aeon_proto::run::RunEvent;
use aeon_proto::timeline::{Item, Subject};
use aeon_proto::{
    ALPN, DecisionRoute, DesktopAction, DesktopDecision, FrameReader, ImageSource, Request, Response, RunInput,
    UpdateMode, parse_pair_uri, truncate, write_frame,
};
use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};
use iroh::endpoint::{Connection, RecvStream, SendStream, presets};
use iroh::{Endpoint, EndpointId, SecretKey};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::AsyncBufReadExt;

#[derive(Parser)]
#[command(about)]
struct Cli {
    /// Where this client keeps its key and the paired host.
    #[arg(long, global = true)]
    home: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Pair using the URI printed by `aeond pair`.
    Pair {
        uri: String,
        #[arg(long, default_value = "aeon CLI")]
        device_name: String,
    },
    Hello,
    /// List recent sessions.
    Ls {
        #[arg(long, default_value_t = 20)]
        limit: usize,
        /// Keep the list open and print each session that changes.
        #[arg(long)]
        watch: bool,
        /// With --watch, also print what Claude waits on in any session, and when it no longer does.
        #[arg(long, requires = "watch")]
        decisions: bool,
    },
    /// Sessions and messages with these words, as the Mac app's search finds them.
    Search {
        query: String,
        #[arg(long)]
        limit: Option<usize>,
        /// Go on before this time, as the last search's end said.
        #[arg(long)]
        before_ms: Option<u64>,
        /// Only this session.
        #[arg(long)]
        session: Option<String>,
    },
    /// Answer a decision `ls --watch --decisions` printed, as a notification's buttons do.
    Decide {
        session_id: String,
        request_id: String,
        /// `allow`, `all-edits`, `auto`, `deny[:why]`, `answers:<json>`, `approve[:mode]`,
        /// `revise[:what]` or `pass`, as the decision's offers say; `answers` takes a JSON list of
        /// `{question, picked, text}`, `auto` puts the session in Auto, and `pass` leaves it to the
        /// window on the Mac.
        answer: String,
    },
    /// Print a session's transcript and follow it.
    Tail {
        session_id: String,
        #[arg(long, default_value_t = 0)]
        from: u64,
        /// Stop once the backlog has been printed.
        #[arg(long)]
        no_follow: bool,
        /// Answer permission requests of a session open at the Mac: allow | deny | ask.
        #[arg(long)]
        answer: Option<String>,
        /// The transcript's lines as Claude wrote them, rather than as the timeline has them.
        #[arg(long)]
        entries: bool,
    },
    /// Send a message to a session on the host, including a Codex thread. During a turn it
    /// waits for the turn to end.
    Say {
        session_id: String,
        text: String,
        /// The message's id, for `send-now`.
        #[arg(long)]
        id: Option<String>,
    },
    /// Send a message that waits for the turn into the turn under way, where the session's mod
    /// can.
    SendNow {
        session_id: String,
        id: String,
    },
    /// Stop the running turn of a session on the host.
    Stop {
        session_id: String,
    },
    /// Compact a session on the host. Use `tail` to follow its progress.
    Compact {
        session_id: String,
    },
    /// Set a mode listed by `agents`, such as `read-only` for Codex.
    Mode {
        session_id: String,
        mode: String,
    },
    /// Pin a session in its desktop sidebar, or reposition a pinned Codex chat.
    Pin {
        session_id: String,
        /// Put this Codex pin immediately before another pin.
        #[arg(long, conflicts_with = "last")]
        before: Option<String>,
        /// Move this Codex pin to the end.
        #[arg(long)]
        last: bool,
    },
    /// Unpin a session in its desktop sidebar.
    Unpin {
        session_id: String,
    },
    /// Put a model and effort over the Mac's for a session open there; neither takes them off.
    Override {
        session_id: String,
        #[arg(long)]
        model: Option<String>,
        #[arg(long)]
        effort: Option<String>,
    },
    /// Put a file on the Mac, as the phone's + does, and print where it went; a message names it
    /// on a line of its own as `[Attached: <path>]`.
    Upload {
        file: PathBuf,
    },
    /// The agents the Mac serves sessions of, with their permission modes, as the phone's mode
    /// menu offers them.
    Agents,
    /// List subfolders on the paired computer, starting at home when no path is given.
    Folders {
        path: Option<String>,
    },
    /// The slash commands a session in a folder can run from a phone, as its composer lists them.
    Commands {
        cwd: String,
        /// The agent's id (`aeon agents`); none for the first.
        #[arg(long)]
        agent: Option<String>,
    },
    /// The models a run can start with, as the phone's model menu lists them.
    Models {
        /// The agent's id (`aeon agents`); none for the first.
        #[arg(long)]
        agent: Option<String>,
    },
    /// Where the decisions of sessions open on the Mac go; with a route, set it first:
    /// while-open | phone | mac.
    Route {
        route: Option<String>,
    },
    /// Where the daemon stands with updating itself, as the phone's Updates screen shows it; with
    /// a flag, do that first.
    Update {
        /// How it updates: auto | check | off.
        #[arg(long)]
        mode: Option<String>,
        /// Ask GitHub for the newest release now.
        #[arg(long)]
        check: bool,
        /// Check, and install a newer release once the daemon runs nothing.
        #[arg(long)]
        install: bool,
    },
    /// What Claude Code keeps on the machine that a phone may carry to another: projects with
    /// their remote and memory, skills, mods, settings keys.
    Claude,
    /// Save a picture as a phone gets it: the INDEX-th of a transcript line, or with --upload a
    /// file a phone sent.
    Image {
        /// Where to write the picture.
        out: PathBuf,
        #[arg(long, requires_all = ["line", "index"], conflicts_with = "upload")]
        session_id: Option<String>,
        #[arg(long)]
        line: Option<u64>,
        #[arg(long)]
        index: Option<u32>,
        /// The path `upload` printed.
        #[arg(long)]
        upload: Option<String>,
    },
    /// Send a prompt: resume a session, or start a new one in --cwd.
    Run {
        prompt: String,
        #[arg(long)]
        session: Option<String>,
        #[arg(long)]
        cwd: Option<String>,
        #[arg(long)]
        mode: Option<String>,
        #[arg(long)]
        model: Option<String>,
        /// low | medium | high | xhigh | max
        #[arg(long)]
        effort: Option<String>,
        /// Fast mode, for a model that has it.
        #[arg(long)]
        fast: bool,
        /// Answer permission prompts automatically: allow | deny.
        #[arg(long)]
        auto: Option<String>,
        /// Print the run's events, as the apps take them, rather than Claude's own messages.
        #[arg(long)]
        events: bool,
    },
    /// Start a session of an agent with a host of its own (`aeon agents`) in a folder, as the
    /// phone's new session does, and print its id: `tail` follows it, `say` writes to it.
    Start {
        agent: String,
        cwd: String,
        text: String,
        #[arg(long)]
        mode: Option<String>,
        #[arg(long)]
        model: Option<String>,
        #[arg(long)]
        effort: Option<String>,
    },
    /// Take over the daemon's run in a session, as a phone does when its app is back in front:
    /// what Claude still asks, then the run as `run` prints it. The stream the run had ends.
    Attach {
        session_id: String,
        /// Answer permission prompts automatically: allow | deny.
        #[arg(long)]
        auto: Option<String>,
        /// Print the run's events, as the apps take them, rather than Claude's own messages.
        #[arg(long)]
        events: bool,
    },
}

#[derive(Serialize, Deserialize)]
struct Host {
    id: String,
    name: Option<String>,
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "warn".into()))
        .with_writer(std::io::stderr)
        .init();
    let cli = Cli::parse();
    let home = match cli.home {
        Some(h) => h,
        None => dirs::config_dir().context("no config dir")?.join("aeon-client"),
    };
    std::fs::create_dir_all(&home)?;
    let endpoint = Endpoint::builder(presets::N0).secret_key(load_key(&home)?).bind().await?;

    match cli.command {
        Command::Pair { uri, device_name } => {
            let info = parse_pair_uri(&uri)?;
            let id: EndpointId = info.endpoint_id.parse().context("bad endpoint id")?;
            let conn = endpoint.connect(id, ALPN).await.context("connecting to the Mac")?;
            let (mut send, mut recv) =
                request(&conn, &Request::Pair { token: info.token, device_name, kind: None }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Paired { host_name }) => {
                    let host = Host { id: info.endpoint_id, name: Some(host_name.clone()) };
                    std::fs::write(home.join("host.json"), serde_json::to_vec_pretty(&host)?)?;
                    println!("paired with {host_name}");
                }
                other => bail!("pairing failed: {other:?}"),
            }
        }
        Command::Hello => {
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::Hello).await?;
            send.finish()?;
            println!("{:?}", recv.next::<Response>().await?);
            print_path(&endpoint, &conn).await;
        }
        Command::Ls { limit, watch, decisions } => {
            let conn = connect(&endpoint, &home).await?;
            let ask = if watch {
                Request::WatchSessions { limit: Some(limit), decisions: decisions.then_some(true) }
            } else {
                Request::ListSessions { limit: Some(limit), before_ms: None }
            };
            let (mut send, mut recv) = request(&conn, &ask).await?;
            if !watch {
                send.finish()?;
            }
            let print = |s: &aeon_proto::SessionInfo| {
                println!(
                    "{}  {:<14} {}{}{}{}  [{}]{}",
                    s.id,
                    s.entrypoint.as_deref().unwrap_or("-"),
                    if s.pinned.is_some() { "📌 " } else { "" },
                    if s.running { "▶ " } else { "" },
                    if s.desktop.as_ref().is_some_and(|d| d.busy) { "◆ " } else { "" },
                    truncate(s.title.as_deref().unwrap_or("(untitled)"), 60),
                    s.cwd.as_deref().map(short_path).unwrap_or_default(),
                    s.last_error.as_deref().map(|e| format!("  ✗ {e}")).unwrap_or_default(),
                );
            };
            while let Some(frame) = recv.next::<Response>().await? {
                match frame {
                    Response::Sessions { sessions, more } => {
                        sessions.iter().for_each(print);
                        if more {
                            eprintln!("… older sessions follow");
                        }
                        if !watch {
                            break;
                        }
                        eprintln!("── watching ──");
                    }
                    Response::Limits { windows, .. } => {
                        let parts: Vec<String> =
                            windows.iter().map(|w| format!("{} {:.0}%", w.kind, w.used_percent)).collect();
                        eprintln!("limits: {}", parts.join(", "));
                    }
                    Response::SessionsChanged { sessions, removed } => {
                        sessions.iter().for_each(|s| {
                            print!("changed  ");
                            print(s);
                        });
                        removed.iter().for_each(|id| println!("removed  {id}"));
                    }
                    Response::Decisions { waiting, settled } => {
                        for d in &waiting {
                            println!(
                                "waits    {} {} {:?}  {}  {}",
                                d.session_id,
                                d.request_id,
                                d.held_by,
                                d.tool_name,
                                truncate(&d.input.to_string(), 60)
                            );
                        }
                        for k in &settled {
                            println!("settled  {} {}", k.session_id, k.request_id);
                        }
                    }
                    Response::Error { message } => bail!(message),
                    other => bail!("{other:?}"),
                }
            }
        }
        Command::Tail { session_id, from, no_follow, answer, entries } => {
            let conn = connect(&endpoint, &home).await?;
            let subscribe = Request::Subscribe {
                session_id: session_id.clone(),
                from_line: Some(from),
                tail: None,
                watch: None,
                timeline: (!entries).then_some(true),
            };
            let (mut send, mut recv) = request(&conn, &subscribe).await?;
            while let Some(resp) = recv.next::<Response>().await? {
                match resp {
                    Response::Entry { line, entry } => {
                        if let Some(text) = describe_entry(&entry) {
                            println!("{line:>5} {text}");
                        }
                    }
                    Response::Record(record) => {
                        for text in record.items.iter().filter_map(describe_item) {
                            println!("{:>5} {text}", record.line);
                        }
                    }
                    Response::AgentStarting { agent } => eprintln!("── starting {agent} on the Mac ──"),
                    Response::CaughtUp { next_line, .. } => {
                        eprintln!("── caught up at line {next_line} ──");
                        if no_follow {
                            send.finish()?;
                        }
                    }
                    Response::PermissionRequest { request_id, tool_name, input, ask, .. } => {
                        println!("? {tool_name} wants: {}", truncate(&input.to_string(), 300));
                        println!("  takes: {}", offers(ask.as_ref()));
                        let decision = match answer.as_deref() {
                            Some("allow") => DesktopDecision::Allow,
                            Some("deny") => DesktopDecision::Deny,
                            Some("ask") => DesktopDecision::Ask,
                            _ => continue,
                        };
                        println!("  → {decision:?}");
                        let action = DesktopAction::Decide {
                            request_id,
                            decision,
                            message: Some("denied from aeon CLI".into()),
                            updated_input: None,
                            updated_permissions: None,
                        };
                        desktop(&conn, &session_id, action).await?;
                    }
                    Response::Error { message } => bail!(message),
                    other => println!("{other:?}"),
                }
            }
        }
        Command::Say { session_id, text, id } => {
            let conn = connect(&endpoint, &home).await?;
            desktop(&conn, &session_id, DesktopAction::Message { text, id }).await?;
            println!("sent");
        }
        Command::SendNow { session_id, id } => {
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::SendMessageNow { session_id, id }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Done) => println!("send now requested"),
                Some(Response::Error { message }) => bail!(message),
                None => bail!("the daemon is older than sending now: update it"),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Pin { session_id, before, last } => {
            let position = (before.is_some() || last).then_some(aeon_proto::PinPosition { before });
            pin(&connect(&endpoint, &home).await?, session_id, true, position).await?;
            println!("pinned");
        }
        Command::Unpin { session_id } => {
            pin(&connect(&endpoint, &home).await?, session_id, false, None).await?;
            println!("unpinned");
        }
        Command::Upload { file } => {
            let data = std::fs::read(&file).with_context(|| format!("reading {}", file.display()))?;
            let name = file.file_name().and_then(|n| n.to_str()).unwrap_or("file").to_string();
            let conn = connect(&endpoint, &home).await?;
            let upload = Request::Upload { name, data: data_encoding::BASE64.encode(&data) };
            let (mut send, mut recv) = request(&conn, &upload).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Uploaded { path }) => println!("[Attached: {path}]"),
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Agents => {
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::ListAgents).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Agents { agents }) => {
                    for agent in agents {
                        let raises = if agent.raises_open { "" } else { ", open sessions only lower their mode" };
                        let places = if agent.workspaces { ", works in its workspaces" } else { "" };
                        let product = agent.product.as_ref().map_or(String::new(), |p| format!(" ({p})"));
                        println!("{}  {}{product}{raises}{places}", agent.id, agent.name);
                        for mode in agent.modes {
                            let rank = mode.rank.map_or("-".to_string(), |r| r.to_string());
                            let offered = if mode.offered { "" } else { "  (not offered)" };
                            let first =
                                if agent.default_mode.as_ref() == Some(&mode.id) { "  (new sessions)" } else { "" };
                            println!("  {rank} {}  {} [{:?}]{offered}{first}", mode.id, mode.title, mode.kind);
                        }
                    }
                }
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Folders { path } => {
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::ListFolders { path }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Folders { path, folders }) => {
                    let parent = PathBuf::from(path);
                    for folder in folders {
                        println!("{}", parent.join(folder).display());
                    }
                }
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Commands { cwd, agent } => {
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::ListCommands { cwd, agent }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Commands { commands }) => {
                    for c in commands {
                        let hint = c.argument_hint.map(|h| format!(" {h}")).unwrap_or_default();
                        println!("/{}{hint}  {}", c.name, c.description);
                    }
                }
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Models { agent } => {
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::ListModels { agent }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Models { models }) => {
                    for m in models {
                        let resolved =
                            m.resolved_model.filter(|r| *r != m.value).map(|r| format!(" → {r}")).unwrap_or_default();
                        let effort = if m.effort_levels.is_empty() {
                            "no effort".to_string()
                        } else {
                            format!(
                                "effort {} (default {})",
                                m.effort_levels.join("/"),
                                m.default_effort.as_deref().unwrap_or("?")
                            )
                        };
                        let fast = if m.fast_mode { ", fast mode" } else { "" };
                        let place = if m.is_default {
                            "default  "
                        } else if m.more {
                            "more  "
                        } else {
                            ""
                        };
                        let short = m.short_name.map(|s| format!(" ({s})")).unwrap_or_default();
                        println!("{place}{}{resolved}  {}{short}  [{effort}{fast}]", m.value, m.display_name);
                    }
                }
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Route { route } => {
            let set = route
                .map(|r| serde_json::from_value::<DecisionRoute>(Value::String(r.replace('-', "_"))))
                .transpose()
                .context("the route is while-open, phone or mac")?;
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::DecisionRoute { set }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::DecisionRoute { route }) => {
                    let said = serde_json::to_value(route)?;
                    println!("{}", said.as_str().unwrap_or_default().replace('_', "-"));
                }
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Update { mode, check, install } => {
            let mode = mode
                .map(|m| serde_json::from_value::<UpdateMode>(Value::String(m)))
                .transpose()
                .context("the mode is auto, check or off")?;
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::Update { mode, check, install }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Update { update }) => println!("{}", serde_json::to_string_pretty(&update)?),
                Some(Response::Error { message }) => bail!(message),
                None => bail!("the daemon closed the stream: it is older than the update request"),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Claude => {
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::ClaudeInventory).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::ClaudeInventory { inventory }) => {
                    for p in &inventory.projects {
                        println!("{}  memory {}  {}", p.remote, p.memory.len(), p.path.as_deref().unwrap_or(&p.key));
                    }
                    let skills: std::collections::BTreeSet<_> =
                        inventory.skills.iter().filter_map(|e| e.path.split('/').nth(1)).collect();
                    println!("skills: {}", skills.into_iter().collect::<Vec<_>>().join(", "));
                    for m in &inventory.plugins {
                        let from = m.source.as_ref().map(|s| format!("{} {}", s.kind, s.value)).unwrap_or_default();
                        println!("mod {}{}  {from}", m.id, if m.enabled { "" } else { " (off)" });
                    }
                    println!("settings: {}", inventory.settings.keys().cloned().collect::<Vec<_>>().join(", "));
                }
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Image { out, session_id, line, index, upload } => {
            let source = match (session_id, line, index, upload) {
                (Some(session_id), Some(line), Some(index), None) => ImageSource::Line { session_id, line, index },
                (None, _, _, Some(path)) => ImageSource::Upload { path },
                _ => bail!("give --session-id with --line and --index, or --upload"),
            };
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::Image { source }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Image { media_type, data }) => {
                    let bytes = data_encoding::BASE64.decode(data.as_bytes()).context("the picture is not base64")?;
                    std::fs::write(&out, &bytes).with_context(|| format!("writing {}", out.display()))?;
                    println!("{media_type}, {} bytes → {}", bytes.len(), out.display());
                }
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Search { query, limit, before_ms, session } => {
            let conn = connect(&endpoint, &home).await?;
            let ask = Request::Search { query, limit, before_ms, session_id: session };
            // Its side stays open: closing it stops the search.
            let (_send, mut recv) = request(&conn, &ask).await?;
            loop {
                match recv.next::<Response>().await? {
                    Some(Response::SearchHits { sessions, messages }) => {
                        for s in &sessions {
                            println!("{}  {}", s.id, truncate(s.title.as_deref().unwrap_or("(untitled)"), 60));
                        }
                        for m in &messages {
                            println!("    {:>6} {:<9} {}", m.line, m.role, m.snippet);
                        }
                    }
                    Some(Response::SearchEnd { more, before_ms }) => {
                        if more {
                            eprintln!("… more before {}", before_ms.unwrap_or_default());
                        }
                        break;
                    }
                    Some(Response::Error { message }) => bail!(message),
                    None => bail!("the daemon is older than search"),
                    other => bail!("{other:?}"),
                }
            }
        }
        Command::Decide { session_id, request_id, answer } => {
            let reply = match answer.split_once(':').unwrap_or((answer.as_str(), "")) {
                ("allow", "") => Reply::Allow,
                ("all-edits", "") => Reply::AllowAlways { scope: "edits".into() },
                ("auto", "") => Reply::AllowAlways { scope: "auto".into() },
                ("deny", note) => Reply::Deny { message: Some(note).filter(|n| !n.is_empty()).map(str::to_string) },
                ("answers", json) => Reply::Answers {
                    answers: serde_json::from_str(json)
                        .context("answers are a JSON list of {\"question\", \"picked\": [...], \"text\"}")?,
                },
                ("approve", mode) => Reply::Approve { mode: Some(mode).filter(|m| !m.is_empty()).map(str::to_string) },
                ("revise", note) => Reply::Revise { message: Some(note).filter(|n| !n.is_empty()).map(str::to_string) },
                ("pass", "") => Reply::Pass,
                _ => bail!(
                    "answer allow, all-edits, auto, deny[:why], answers:<json>, approve[:mode], revise[:what] or pass, not {answer}"
                ),
            };
            let conn = connect(&endpoint, &home).await?;
            let (mut send, mut recv) = request(&conn, &Request::Reply { session_id, request_id, reply }).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Done) => {}
                Some(Response::Error { message }) => bail!(message),
                None => bail!("the daemon is older than reply"),
                other => bail!("unexpected answer: {other:?}"),
            }
            println!("{answer} sent");
        }
        Command::Stop { session_id } => {
            let conn = connect(&endpoint, &home).await?;
            desktop(&conn, &session_id, DesktopAction::Interrupt).await?;
            println!("stop requested");
        }
        Command::Compact { session_id } => {
            let conn = connect(&endpoint, &home).await?;
            desktop(&conn, &session_id, DesktopAction::Compact).await?;
            println!("compact sent");
        }
        Command::Mode { session_id, mode } => {
            let conn = connect(&endpoint, &home).await?;
            desktop(&conn, &session_id, DesktopAction::SetMode { mode }).await?;
            println!("mode sent");
        }
        Command::Override { session_id, model, effort } => {
            let conn = connect(&endpoint, &home).await?;
            let title = model.clone().map(|m| effort.as_ref().map_or(m.clone(), |e| format!("{m} · {e}")));
            desktop(&conn, &session_id, DesktopAction::Override { model, effort, title }).await?;
            println!("override sent");
        }
        Command::Run { prompt, session, cwd, mode, model, effort, fast, auto, events } => {
            let conn = connect(&endpoint, &home).await?;
            let req = Request::Run {
                session_id: session,
                cwd,
                prompt,
                permission_mode: mode,
                model,
                thinking: None,
                effort,
                fast: fast.then_some(true),
                // Lost, the run is taken over again with `attach`.
                rejoins: Some(true),
                events: events.then_some(true),
            };
            let (send, recv) = request(&conn, &req).await?;
            print_run(send, recv, auto.as_deref()).await?;
        }
        Command::Start { agent, cwd, text, mode, model, effort } => {
            let conn = connect(&endpoint, &home).await?;
            let start = Request::Start { agent, cwd, text, id: None, mode, model, effort };
            let (mut send, mut recv) = request(&conn, &start).await?;
            send.finish()?;
            match recv.next::<Response>().await? {
                Some(Response::Started { session_id }) => println!("{session_id}"),
                Some(Response::Error { message }) => bail!(message),
                other => bail!("unexpected answer: {other:?}"),
            }
        }
        Command::Attach { session_id, auto, events } => {
            let conn = connect(&endpoint, &home).await?;
            let (send, recv) =
                request(&conn, &Request::AttachRun { session_id, events: events.then_some(true) }).await?;
            print_run(send, recv, auto.as_deref()).await?;
        }
    }
    endpoint.close().await;
    Ok(())
}

/// Prints a run's frames, answering its permission requests, until it ends; after a turn's
/// result it closes its side, and Claude exits, unless a message that waited begins another or
/// Claude left work in the background, whose end it answers with a turn of its own.
async fn print_run(mut send: SendStream, mut recv: FrameReader<RecvStream>, auto: Option<&str>) -> Result<()> {
    let mut stdin = tokio::io::BufReader::new(tokio::io::stdin()).lines();
    let mut turn_follows = false;
    let mut tasks = std::collections::HashSet::new();
    while let Some(resp) = recv.next::<Response>().await? {
        match resp {
            Response::Claude { event } => {
                if let Some(text) = describe_event(&event) {
                    println!("{text}");
                }
                if let Some(id) = event.get("task_id").and_then(Value::as_str) {
                    match event.get("subtype").and_then(Value::as_str) {
                        Some("task_started") => tasks.insert(id.to_string()),
                        Some("task_notification") => tasks.remove(id),
                        _ => false,
                    };
                }
                if event.get("type").and_then(Value::as_str) == Some("result")
                    && !std::mem::take(&mut turn_follows)
                    && tasks.is_empty()
                {
                    // One turn is enough for this tool: close our side, Claude exits.
                    send.finish()?;
                }
            }
            Response::RunEvent { event } => {
                if let Some(text) = describe_run_event(&event) {
                    println!("{text}");
                }
                match event {
                    RunEvent::Tasks { tasks: now } => tasks = now.into_iter().map(|task| task.id).collect(),
                    RunEvent::TurnEnded { .. } if !std::mem::take(&mut turn_follows) && tasks.is_empty() => {
                        send.finish()?;
                    }
                    _ => {}
                }
            }
            Response::MessageSent { id } => {
                println!("→ message {id} went to Claude, its turn follows");
                turn_follows = true;
            }
            Response::PermissionRequest { request_id, tool_name, input, description, ask, .. } => {
                println!("? {tool_name} wants: {}", truncate(&input.to_string(), 300));
                println!("  takes: {}", offers(ask.as_ref()));
                if let Some(d) = description {
                    println!("  ({d})");
                }
                let allow = match auto {
                    Some("allow") => true,
                    Some("deny") => false,
                    _ => {
                        print!("  allow? [y/N] ");
                        std::io::stdout().flush()?;
                        matches!(stdin.next_line().await?.as_deref().map(str::trim), Some("y" | "Y" | "yes"))
                    }
                };
                println!("  → {}", if allow { "allowed" } else { "denied" });
                let decision = RunInput::PermissionDecision {
                    request_id,
                    allow,
                    message: None,
                    updated_input: None,
                    updated_permissions: None,
                };
                write_frame(&mut send, &decision).await?;
            }
            Response::RunFinished { session_id, exit_code } => {
                println!("■ finished: session {} exit {:?}", session_id.unwrap_or_default(), exit_code);
            }
            Response::RunAttached { started_at_ms, in_turn } => {
                let ago = now_ms().saturating_sub(started_at_ms) / 1000;
                let doing = if in_turn { "in a turn" } else { "between turns" };
                println!("■ attached: Claude has been running for {ago} s, {doing}");
            }
            Response::Error { message } => eprintln!("error: {message}"),
            other => println!("{other:?}"),
        }
    }
    Ok(())
}

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

async fn connect(endpoint: &Endpoint, home: &std::path::Path) -> Result<Connection> {
    let host: Host = serde_json::from_slice(
        &std::fs::read(home.join("host.json")).context("not paired yet: run `aeon pair <uri>`")?,
    )?;
    let id: EndpointId = host.id.parse()?;
    endpoint.connect(id, ALPN).await.context("connecting to the Mac")
}

async fn request(conn: &Connection, req: &Request) -> Result<(SendStream, FrameReader<RecvStream>)> {
    let (mut send, recv) = conn.open_bi().await?;
    write_frame(&mut send, req).await?;
    Ok((send, FrameReader::new(recv)))
}

async fn desktop(conn: &Connection, session_id: &str, action: DesktopAction) -> Result<()> {
    let (mut send, mut recv) = request(conn, &Request::Desktop { session_id: session_id.to_string(), action }).await?;
    send.finish()?;
    match recv.next::<Response>().await? {
        Some(Response::Done) => Ok(()),
        Some(Response::Error { message }) => bail!(message),
        other => bail!("unexpected answer: {other:?}"),
    }
}

async fn pin(
    conn: &Connection,
    session_id: String,
    pinned: bool,
    position: Option<aeon_proto::PinPosition>,
) -> Result<()> {
    let (mut send, mut recv) = request(conn, &Request::Pin { session_id, pinned, position }).await?;
    send.finish()?;
    match recv.next::<Response>().await? {
        Some(Response::Done) => Ok(()),
        Some(Response::Error { message }) => bail!(message),
        None => bail!("the daemon is older than pinning: update it"),
        other => bail!("unexpected answer: {other:?}"),
    }
}

async fn print_path(endpoint: &Endpoint, conn: &Connection) {
    if let Some(info) = endpoint.remote_info(conn.remote_id()).await {
        println!("path: {info:?}");
    }
}

fn load_key(home: &std::path::Path) -> Result<SecretKey> {
    let path = home.join("secret.key");
    if let Ok(hex) = std::fs::read_to_string(&path) {
        let bytes: [u8; 32] =
            data_encoding::HEXLOWER.decode(hex.trim().as_bytes())?.try_into().ok().context("bad key")?;
        return Ok(SecretKey::from_bytes(&bytes));
    }
    let key = SecretKey::generate();
    std::fs::write(&path, data_encoding::HEXLOWER.encode(&key.to_bytes()))?;
    Ok(key)
}

fn short_path(p: &str) -> String {
    let home = dirs::home_dir().map(|h| h.to_string_lossy().into_owned()).unwrap_or_default();
    p.replacen(&home, "~", 1)
}

/// One line for a transcript entry, or None for bookkeeping entries.
/// One line of a record's item, as the tail prints it.
/// The replies a decision takes, as `decide` names them.
fn offers(ask: Option<&Ask>) -> String {
    let Some(ask) = ask else { return "(an older daemon doesn't say)".into() };
    let named: Vec<String> = ask
        .offers
        .iter()
        .map(|offer| match offer {
            Offer::Allow => "allow".into(),
            Offer::AllowAlways { scope } if scope == "edits" => "all-edits".into(),
            Offer::AllowAlways { scope } if scope == "auto" => "auto".into(),
            Offer::AllowAlways { scope } => format!("always:{scope}"),
            Offer::Deny { note: true } => "deny[:why]".into(),
            Offer::Deny { note: false } => "deny".into(),
            Offer::Answers => "answers".into(),
            Offer::Approve { modes } if modes.is_empty() => "approve".into(),
            Offer::Approve { modes } => format!("approve[:{}]", modes.join("|")),
            Offer::Revise => "revise[:what]".into(),
            Offer::Unknown => "?".into(),
        })
        .collect();
    format!("{:?}: {}", ask.kind, named.join(", "))
}

fn describe_item(item: &Item) -> Option<String> {
    let line = |text: &str| truncate(&text.replace('\n', " "), 160);
    Some(match item {
        Item::User { text, pictures } if pictures.is_empty() => format!("user      {}", line(text)),
        Item::User { text, pictures } => format!("user      {} [{} pictures]", line(text), pictures.len()),
        Item::Text { text } => format!("assistant {}", line(text)),
        Item::TurnError { kind, text } => format!("error     {kind}: {}", line(text)),
        Item::Thinking { text } if text.is_empty() => "thinking".into(),
        Item::Thinking { text } => format!("thinking  {}", line(text)),
        Item::Call { tool, .. } => {
            let subject = match &tool.subject {
                Some(Subject::Path(path)) => path.as_str(),
                Some(Subject::Text(text)) => text.as_str(),
                None => "",
            };
            let kind = serde_json::to_value(&tool.kind).ok()?.get("kind")?.as_str()?.to_string();
            format!("call      {kind} {} {}", tool.name, line(subject))
        }
        Item::Result(result) => {
            format!("{}    {}", if result.error { "failed" } else { "result" }, line(&result.output))
        }
        Item::Notice { notice } => format!("notice    {}", serde_json::to_string(notice).ok()?),
        Item::TaskEnded { status, .. } => format!("task      {status:?}"),
        Item::TurnEnded { duration_ms } => format!("done      in {:.1} s", *duration_ms as f64 / 1000.0),
        Item::Unknown => return None,
    })
}

fn describe_entry(e: &Value) -> Option<String> {
    let kind = e.get("type")?.as_str()?;
    match kind {
        "user" | "assistant" => {
            let content = e.get("message")?.get("content")?;
            let text = content_text(content);
            (!text.is_empty()).then(|| format!("{:<9} {}", kind, truncate(&text.replace('\n', " "), 160)))
        }
        "custom-title" => Some(format!("title     {}", e.get("customTitle")?.as_str()?)),
        _ => None,
    }
}

/// A run's event as a line, as the apps show it; `None` for one they show only as a state.
fn describe_run_event(event: &RunEvent) -> Option<String> {
    Some(match event {
        RunEvent::Started { session_id } => format!("● session {session_id}"),
        RunEvent::TurnStarted => "● turn".into(),
        RunEvent::ThinkingStarted => "… thinking".into(),
        RunEvent::Thinking { text } => format!("… {}", truncate(text, 200)),
        RunEvent::Tasks { tasks } => {
            let titles: Vec<_> = tasks.iter().map(|task| task.title.as_deref().unwrap_or(&task.id)).collect();
            format!("◌ tasks: {}", if titles.is_empty() { "none".into() } else { titles.join(", ") })
        }
        RunEvent::Compacting { since_ms: Some(_) } => "◌ compacting the conversation".into(),
        RunEvent::Compacting { since_ms: None } => "◌ conversation compacted".into(),
        RunEvent::TurnEnded { outcome, error, duration_ms, steps, limit_share, session_cost_usd, next_line } => {
            let mut told = vec![format!("{outcome:?}")];
            told.extend(error.as_ref().map(|e| format!("error: {}", truncate(e, 200))));
            told.extend(duration_ms.map(|ms| format!("{:.1} s", ms as f64 / 1000.0)));
            told.extend(steps.map(|n| format!("{n} steps")));
            told.extend(limit_share.map(|share| format!("{share:.1}% of the five-hour limit")));
            told.extend(session_cost_usd.map(|usd| format!("session ${usd:.2}")));
            told.extend(next_line.map(|line| format!("before line {line}")));
            format!("✓ turn ended: {}", told.join(", "))
        }
        RunEvent::ThinkingEnded | RunEvent::Unknown => return None,
    })
}

fn describe_event(e: &Value) -> Option<String> {
    let kind = e.get("type")?.as_str()?;
    match kind {
        "system" if e.get("subtype").and_then(Value::as_str) == Some("init") => Some(format!(
            "● session {} ({})",
            e.get("session_id")?.as_str()?,
            e.get("model").and_then(Value::as_str).unwrap_or("?")
        )),
        "system" if e.get("subtype").and_then(Value::as_str) == Some("task_started") => {
            Some(format!("◌ task: {}", e.get("description").and_then(Value::as_str).unwrap_or("?")))
        }
        "system" if e.get("subtype").and_then(Value::as_str) == Some("task_notification") => {
            Some(format!("◌ task ended: {}", e.get("status").and_then(Value::as_str).unwrap_or("?")))
        }
        "system" if e.get("subtype").and_then(Value::as_str) == Some("status") => {
            match e.get("status").and_then(Value::as_str) {
                Some("compacting") => Some("◌ compacting the conversation".into()),
                _ => None,
            }
        }
        "system" if e.get("subtype").and_then(Value::as_str) == Some("compact_boundary") => {
            Some("◌ conversation compacted".into())
        }
        "assistant" | "user" => {
            let text = content_text(e.get("message")?.get("content")?);
            (!text.is_empty()).then(|| format!("{kind} {}", truncate(&text, 400)))
        }
        "result" => Some(format!("✓ result: {}", truncate(e.get("result").and_then(Value::as_str).unwrap_or(""), 400))),
        _ => None,
    }
}

fn content_text(content: &Value) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter_map(|b| match b.get("type")?.as_str()? {
                "text" => Some(b.get("text")?.as_str()?.to_string()),
                "tool_use" => Some(format!(
                    "[tool_use {} {}]",
                    b.get("name")?.as_str()?,
                    truncate(&b.get("input")?.to_string(), 120)
                )),
                "tool_result" => Some(format!(
                    "[tool_result {}]",
                    truncate(&content_text(b.get("content").unwrap_or(&Value::Null)), 120)
                )),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}
