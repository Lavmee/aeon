//! Push notifications to paired phones, through Apple's push service (APNs). They tell of a
//! session that waits for a decision (a permission, Claude's question, a plan) while nobody uses
//! the Mac, or whenever no phone has the session open if a phone picked them first
//! (`DecisionRoute::Phone`): then the daemon holds the decision for a phone, as it does while a
//! phone has the session open, and the push brings the phone to it. A phone that asks for them
//! also hears when Claude finishes a turn nobody sees: in a session open on the Mac while nobody
//! uses it, or in one this daemon runs for a phone, which the Mac doesn't show at all.
//!
//! A push goes one of two ways, as the phone said (`Request::SetPush`):
//! - Straight to APNs, for an app the developer built for themselves: signed with their own key,
//!   `AuthKey_<key id>.p8` from their Apple developer account, put in the daemon's home, for the
//!   phone's token, app and team. Without the key these phones get no pushes.
//! - Through a push relay (`aeon_proto::push`), for the app from the App Store, whose key only
//!   its developer has: the phone gives a handle the relay made for this machine, and a key. What
//!   the push says is sealed with that key for the phone alone, and the request signed with this
//!   machine's endpoint key, for the relay to know it comes from the machine the handle is for.
//!
//! Without a phone that asked, there are no pushes and the Mac shows its dialogs as before.
//!
//! On a Linux server the same holds, with the terminals in place of the keyboard: nobody typing
//! in one for two minutes, or none open, and the server is left alone.

mod words;

use words::{Lang, Phrase};

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use aeon_apns::{Apns, Key, Push};
use aeon_proto::push::{Failure, Notify, SIGNATURE_HEADER};
use aeon_proto::timeline::{Subject, ToolKind};
use aeon_proto::{PushRelay, PushTarget};
use anyhow::{Context, Result, anyhow, bail};
use iroh::SecretKey;
use serde_json::{Value, json};
use tokio::sync::broadcast::error::RecvError;

use crate::desktop::{DesktopEvent, PermissionAsk};
use crate::ending::{self, Ending};
use crate::index::FileStat;
use crate::run::RunNews;
use crate::server::Daemon;
use crate::sessions;

/// What a push is about: every phone that takes pushes hears of decisions, only those that asked
/// of finished turns. A relay learns this much, for words to show when the phone can't open the
/// sealed ones.
pub use aeon_proto::push::Kind;

/// Nobody touched the keyboard or the mouse (on a server: typed in a terminal) for this long:
/// the Mac is left alone.
const IDLE_AFTER: Duration = Duration::from_secs(120);
/// How often the Mac is looked at.
const CHECK_EVERY: Duration = Duration::from_secs(10);
/// A push's words, at most.
const MAX_BODY_CHARS: usize = 180;
/// A finished turn's push, with the recap or Claude's last words, at most.
const MAX_FINISHED_CHARS: usize = 280;
/// A turn's last records reach the transcript a moment after it ends.
const SETTLE: Duration = Duration::from_millis(1500);
/// A relay's handle is a few hundred characters; anything much longer is none.
const MAX_HANDLE_CHARS: usize = 1024;

pub struct Pusher {
    home: PathBuf,
    client: reqwest::Client,
    apns: Apns,
    /// This machine's endpoint key: it signs what the machine asks of a push relay, which knows the
    /// machine by its endpoint id.
    secret: SecretKey,
}

/// What a push says, and the session it opens.
#[derive(Debug, Clone, PartialEq)]
pub struct Alert {
    /// The session's name, as written: the same in every language.
    pub title: String,
    pub body: Words,
    pub session: String,
    pub kind: Kind,
}

/// What a push says, in every language the app speaks: the phone's `PushTarget.language` picks one,
/// English for a phone that names none (an app from before the field).
#[derive(Debug, Clone, PartialEq)]
pub struct Words([String; Lang::ALL.len()]);

impl Words {
    fn new(phrase: Phrase) -> Self {
        Self(Lang::ALL.map(|lang| phrase.text(lang).to_string()))
    }

    /// The phrase with `value` (a command, a file, Claude's words) in place of its `{}`.
    fn with(phrase: Phrase, value: &str) -> Self {
        Self(Lang::ALL.map(|lang| phrase.text(lang).replacen("{}", value, 1)))
    }

    fn get(&self, lang: Lang) -> &str {
        &self.0[lang as usize]
    }

    /// The words for this phone.
    fn for_target(&self, target: &PushTarget) -> &str {
        self.get(Lang::of(target.language.as_deref()))
    }

    fn map(self, f: impl Fn(&str) -> String) -> Self {
        Self(self.0.map(|text| f(&text)))
    }
}

/// Why a push didn't go.
#[derive(Debug)]
enum Unsent {
    /// The phone's address no longer takes pushes: forgotten until the phone gives a new one.
    Gone(String),
    Failed(anyhow::Error),
}

impl From<aeon_apns::Error> for Unsent {
    fn from(e: aeon_apns::Error) -> Self {
        match e {
            aeon_apns::Error::Gone(reason) => Unsent::Gone(reason),
            other => Unsent::Failed(anyhow!(other)),
        }
    }
}

impl Pusher {
    pub fn new(home: &Path, secret: SecretKey) -> Result<Self> {
        let client = aeon_apns::client()?;
        Ok(Self { home: home.to_path_buf(), apns: Apns::new(client.clone()), client, secret })
    }

    /// Pushes can go: a phone takes them through a relay, or straight from here with the key here.
    pub fn ready(&self, daemon: &Daemon) -> bool {
        let key = Key::find(&self.home).is_some();
        daemon.store.push_targets().iter().any(|(_, target)| target.relay.is_some() || key)
    }

    /// Sends the alert to every phone that takes pushes of its kind; forgets an address that no
    /// longer takes them.
    pub async fn send(&self, daemon: &Daemon, host: &str, alert: &Alert) {
        let key = Key::find(&self.home);
        for (device, target) in wanting(daemon.store.push_targets(), alert.kind) {
            if target.relay.is_none() && key.is_none() {
                continue;
            }
            match self.send_one(key.as_ref(), &target, host, alert).await {
                Ok(()) => tracing::info!(device = %short(&device), session = %alert.session, "push sent"),
                Err(Unsent::Gone(why)) => {
                    tracing::info!(device = %short(&device), "push address gone ({why}); forgotten");
                    let _ = daemon.store.forget_push(&device, &target);
                }
                Err(Unsent::Failed(e)) => tracing::warn!(device = %short(&device), "push not sent: {e:#}"),
            }
        }
    }

    /// A push to one phone to show that pushes reach it, or why they don't.
    pub async fn test(&self, daemon: &Daemon, device: &str) -> Result<()> {
        let Some((_, target)) = daemon.store.push_targets().into_iter().find(|(id, _)| id == device) else {
            bail!("this phone has not given the Mac its push token")
        };
        let key = Key::find(&self.home);
        if target.relay.is_none() && key.is_none() {
            bail!("no APNs key on the Mac: put AuthKey_<key id>.p8 in {}", self.home.display())
        }
        let alert = Alert {
            title: "Aeon".into(),
            body: Words::new(if cfg!(target_os = "macos") { Phrase::TestMac } else { Phrase::TestServer }),
            session: String::new(),
            kind: Kind::Test,
        };
        match self.send_one(key.as_ref(), &target, &daemon.endpoint_id, &alert).await {
            Ok(()) => Ok(()),
            Err(Unsent::Gone(why)) => {
                let _ = daemon.store.forget_push(device, &target);
                bail!("the phone's push address is gone ({why}); the app gives a new one when it starts")
            }
            Err(Unsent::Failed(e)) => Err(e),
        }
    }

    async fn send_one(&self, key: Option<&Key>, target: &PushTarget, host: &str, alert: &Alert) -> Result<(), Unsent> {
        if let Some(relay) = &target.relay {
            return self.send_relayed(relay, target, alert).await;
        }
        let key = key.ok_or_else(|| Unsent::Failed(anyhow!("no APNs key on the Mac")))?;
        let payload = payload(host, alert, target);
        // A newer push of the session takes the place of the older.
        let collapse = collapse_id(if alert.session.is_empty() { "test" } else { &alert.session });
        let push = Push {
            token: &target.token,
            topic: &target.topic,
            team: &target.team,
            sandbox: target.sandbox,
            collapse: Some(&collapse),
            payload: &payload,
        };
        Ok(self.apns.send(key, &push).await?)
    }

    /// Through the relay: the words sealed for the phone, the request signed by this machine.
    async fn send_relayed(&self, relay: &PushRelay, target: &PushTarget, alert: &Alert) -> Result<(), Unsent> {
        let key = phone_key(&relay.key).map_err(Unsent::Failed)?;
        let words = json!({ "title": alert.title, "body": alert.body.for_target(target), "session": alert.session });
        let request = Notify {
            handle: relay.handle.clone(),
            kind: alert.kind,
            collapse: Some(if alert.session.is_empty() {
                "test".into()
            } else {
                hidden_collapse_id(&key, &alert.session)
            }),
            sealed: seal(&key, words.to_string().as_bytes(), random_nonce()),
            at: crate::store::now_ms() / 1000,
        };
        let body = serde_json::to_vec(&request).expect("plain JSON");
        let signature = data_encoding::BASE64.encode(&self.secret.sign(&body).to_bytes());
        let response = self
            .client
            .post(format!("{}/v1/notify", relay.url.trim_end_matches('/')))
            .header(SIGNATURE_HEADER, signature)
            .header("content-type", "application/json")
            .body(body)
            .send()
            .await
            .map_err(|e| Unsent::Failed(anyhow!(e).context("reaching the push relay")))?;
        let status = response.status();
        if status.is_success() {
            return Ok(());
        }
        let error = response
            .bytes()
            .await
            .ok()
            .and_then(|b| serde_json::from_slice::<Failure>(&b).ok())
            .map(|f| f.error)
            .unwrap_or_default();
        if status.as_u16() == 410 {
            return Err(Unsent::Gone(error));
        }
        Err(Unsent::Failed(anyhow!("the push relay answered {status}: {error}")))
    }
}

/// Whether pushes can go where the phone says, checked when it says so: a token with its app and
/// team, or a relay over HTTPS (plain HTTP only on this machine, for a relay under development)
/// with a handle and a 32-byte key.
pub fn check_target(target: &PushTarget) -> Result<()> {
    let Some(relay) = &target.relay else {
        if target.token.is_empty() || target.topic.is_empty() || target.team.is_empty() {
            bail!("a push target needs a token, an app and a team, or a relay");
        }
        return Ok(());
    };
    let local = ["http://127.0.0.1:", "http://localhost:", "http://[::1]:"].iter().any(|p| relay.url.starts_with(p));
    if !relay.url.starts_with("https://") && !local {
        bail!("the push relay must be reached over https://");
    }
    if relay.handle.is_empty() || relay.handle.len() > MAX_HANDLE_CHARS {
        bail!("not a push relay handle");
    }
    phone_key(&relay.key).map(|_| ())
}

/// Watches the Mac and the sessions: while nobody uses the Mac and a phone takes pushes, the
/// sessions' decisions are held for phones, and each one held for none pushes. Turns that end
/// unseen push too, to the phones that asked, and what a run of this daemon's asks while its phone
/// is away.
pub async fn run(daemon: Arc<Daemon>, pusher: Arc<Pusher>) {
    let host = daemon.endpoint_id.clone();
    let watcher = {
        let daemon = daemon.clone();
        let pusher = pusher.clone();
        async move {
            let mut tick = tokio::time::interval(CHECK_EVERY);
            loop {
                tick.tick().await;
                let idle = tokio::task::spawn_blocking(idle_time).await.ok().flatten();
                let ready = pusher.ready(&daemon);
                daemon.desktop.set_pushes(ready);
                daemon.desktop.set_away(idle.is_some_and(|idle| idle >= IDLE_AFTER) && ready);
            }
        }
    };
    tokio::spawn(watcher);

    let mut events = daemon.desktop.events();
    let mut runs = daemon.news.subscribe();
    // Whether each session open on the Mac is in a turn, as its mod last said.
    let mut busy: HashMap<String, bool> = HashMap::new();
    loop {
        tokio::select! {
            event = events.recv() => {
                let event = match event {
                    Ok(event) => event,
                    Err(RecvError::Lagged(_)) => continue,
                    Err(RecvError::Closed) => return,
                };
                match &*event {
                    DesktopEvent::Permission { session, ask, calls } => {
                        // A phone with the session open shows it already.
                        if *calls && session_enabled(&daemon, session) && !daemon.desktop.watched(session) {
                            let body = waiting_text(ask);
                            alert(&daemon, &pusher, &host, session.clone(), Kind::Decision, async move { Some(body) });
                        }
                    }
                    DesktopEvent::State { session, presence } => {
                        let now = presence.as_ref().is_some_and(|p| p.busy);
                        let was = match presence {
                            Some(_) => busy.insert(session.clone(), now),
                            None => busy.remove(session),
                        };
                        // The Mac shows the session: its turn's end is told only while nobody
                        // is at the Mac.
                        if was == Some(true) && !now && presence.is_some() && daemon.desktop.is_away() {
                            finished(&daemon, &pusher, &host, session);
                        }
                    }
                    _ => {}
                }
            }
            news = runs.recv() => {
                match news {
                    // A turn of a run for a phone, which the Mac doesn't show.
                    Ok(RunNews::TurnEnded { session }) => finished(&daemon, &pusher, &host, &session),
                    // The run's phone is gone, its app in the background: only it can answer.
                    Ok(RunNews::Asks { session, ask }) => {
                        if !daemon.desktop.watched(&session) {
                            let body = waiting_text(&ask);
                            alert(&daemon, &pusher, &host, session, Kind::Decision, async move { Some(body) });
                        }
                    }
                    // What waits changed: the decisions' own frames tell clients.
                    Ok(RunNews::Waiting) => {}
                    Err(RecvError::Lagged(_)) => continue,
                    Err(RecvError::Closed) => return,
                }
            }
        }
    }
}

/// A turn ended in a session no phone has open: a push says how, to the phones that asked.
fn finished(daemon: &Arc<Daemon>, pusher: &Arc<Pusher>, host: &str, session: &str) {
    if !session_enabled(daemon, session)
        || daemon.desktop.watched(session)
        || wanting(daemon.store.push_targets(), Kind::Finished).is_empty()
    {
        return;
    }
    let (daemon_for_turn, id) = (daemon.clone(), session.to_string());
    alert(daemon, pusher, host, session.to_string(), Kind::Finished, async move {
        tokio::time::sleep(SETTLE).await;
        let ending = if daemon_for_turn.hosted.knows(&id) {
            // A host's last records: a page is a turn's end and more.
            let page = daemon_for_turn.hosted.history(&id, u64::MAX, 40).await.ok()?;
            ending::of_records(page.records.into_iter())
        } else {
            let projects = daemon_for_turn.projects_dir.clone();
            let read = move || ending::last_turn(&sessions::find_session_file(&projects, &id).ok()?);
            tokio::task::spawn_blocking(read).await.ok().flatten()
        };
        finished_text(&ending?)
    });
}

/// Whether the session's harness is enabled on this daemon.
fn session_enabled(daemon: &Daemon, session: &str) -> bool {
    match daemon.hosted.any_agent_of(session) {
        Some(agent) => daemon.policy.enabled(&agent),
        None => daemon.policy.enabled(crate::agents::claude::ID),
    }
}

/// Sends a push about the session, titled by its name, with the words `body` finds; none when it
/// finds none.
fn alert<F>(daemon: &Arc<Daemon>, pusher: &Arc<Pusher>, host: &str, session: String, kind: Kind, body: F)
where
    F: Future<Output = Option<Words>> + Send + 'static,
{
    let (daemon, pusher, host) = (daemon.clone(), pusher.clone(), host.to_string());
    tokio::spawn(async move {
        let Some(body) = body.await else { return };
        let title = match daemon.hosted.agent_of(&session) {
            Some(agent) => {
                daemon.hosted.title(&session).map(|t| one_line(&t, 80)).unwrap_or_else(|| daemon.hosted.name(&agent))
            }
            None => {
                let (daemon, session) = (daemon.clone(), session.clone());
                let read = move || session_title(&daemon.projects_dir, &daemon.index, &session);
                tokio::task::spawn_blocking(read).await.ok().flatten().unwrap_or_else(|| "Claude".into())
            }
        };
        let alert = Alert { title, body, session, kind };
        pusher.send(&daemon, &host, &alert).await;
    });
}

/// The phones that take pushes of this kind.
fn wanting(targets: Vec<(String, PushTarget)>, kind: Kind) -> Vec<(String, PushTarget)> {
    targets.into_iter().filter(|(_, target)| kind != Kind::Finished || target.finished == Some(true)).collect()
}

/// How long since the keyboard or the mouse was last used; `None` when that can't be read.
#[cfg(target_os = "macos")]
fn idle_time() -> Option<Duration> {
    let out = std::process::Command::new("/usr/sbin/ioreg")
        .args(["-c", "IOHIDSystem", "-r", "-d", "1", "-k", "HIDIdleTime"])
        .output()
        .ok()?;
    parse_idle(&String::from_utf8_lossy(&out.stdout))
}

/// How long since anyone typed in a terminal. A server has no keyboard of its own: someone who
/// could answer Claude there is in a terminal (SSH, tmux), and a terminal's access time is its
/// last input, as `w` reads it. With no terminal open nobody is there at all.
#[cfg(not(target_os = "macos"))]
fn idle_time() -> Option<Duration> {
    let last = std::fs::read_dir("/dev/pts")
        .ok()?
        .flatten()
        .filter(|entry| entry.file_name().to_str().is_some_and(|name| name.bytes().all(|b| b.is_ascii_digit())))
        .filter_map(|entry| entry.metadata().ok()?.accessed().ok())
        .max();
    Some(last.map_or(Duration::MAX, |at| at.elapsed().unwrap_or_default()))
}

/// `"HIDIdleTime" = 703790750`, in nanoseconds.
#[cfg(any(target_os = "macos", test))]
fn parse_idle(ioreg: &str) -> Option<Duration> {
    let line = ioreg.lines().find(|l| l.contains("\"HIDIdleTime\""))?;
    let nanos: u64 = line.rsplit('=').next()?.trim().parse().ok()?;
    Some(Duration::from_nanos(nanos))
}

/// The session's name as the phone's list shows it.
pub(crate) fn session_title(projects: &Path, index: &crate::index::Index, session: &str) -> Option<String> {
    let path = sessions::find_session_file(projects, session).ok()?;
    let meta = std::fs::metadata(&path).ok()?;
    let file = FileStat { path, modified: meta.modified().ok()?, len: meta.len() };
    let info = index.summary(&file).ok()??;
    let folder = info.cwd.as_deref().and_then(|c| Path::new(c).file_name()).map(|n| n.to_string_lossy().into_owned());
    info.title.or(info.last_prompt).or(folder).map(|t| one_line(&t, 80))
}

/// What the session waits for, in the phone's words: the question, the command, the file.
fn waiting_text(ask: &PermissionAsk) -> Words {
    let tool = &ask.tool;
    let file = || match &tool.subject {
        Some(Subject::Path(path)) => {
            Some(Path::new(path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.clone()))
        }
        _ => None,
    };
    let said = match &tool.kind {
        ToolKind::Question { questions } => {
            questions.first().map(|q| Words::with(Phrase::Asks, &one_line(&q.question, MAX_BODY_CHARS)))
        }
        ToolKind::Plan { .. } => Some(Words::new(Phrase::PlanWaits)),
        ToolKind::Command { command, .. } if !command.trim().is_empty() => {
            Some(Words::with(Phrase::AllowCommand, &one_line(command, MAX_BODY_CHARS)))
        }
        ToolKind::Edit { .. } | ToolKind::Write { .. } => file().map(|f| Words::with(Phrase::AllowEdit, &f)),
        ToolKind::Fetch => match &tool.subject {
            Some(Subject::Text(url)) => Some(Words::with(Phrase::AllowOpening, &one_line(url, MAX_BODY_CHARS))),
            _ => None,
        },
        _ => None,
    };
    let said = said.unwrap_or_else(|| Words::with(Phrase::AllowTool, &tool.name));
    said.map(|s| one_line(s, MAX_BODY_CHARS))
}

/// How the turn ended, in the phone's words: "Done." with Claude's question and recap, or its last
/// words; "Stopped…" with why. None for a turn someone stopped: they know.
fn finished_text(ending: &Ending) -> Option<Words> {
    let words = match ending {
        Ending::Interrupted => return None,
        Ending::NextStep { recap, ask: Some(ask) } if recap.is_empty() => Words::with(Phrase::DoneWith, ask),
        Ending::NextStep { recap, ask: Some(ask) } => Words::with(Phrase::DoneWith, &format!("{ask}\n{recap}")),
        Ending::NextStep { recap, ask: None } => Words::with(Phrase::DoneWith, recap),
        Ending::Said(text) if text.is_empty() => Words::new(Phrase::Done),
        Ending::Said(text) => Words::with(Phrase::DoneWith, &ending::plain(text)),
        Ending::Failed { kind, text } => match kind.as_str() {
            "rate_limit" => Words::new(Phrase::LimitRanOut),
            "authentication_failed" => {
                Words::new(if cfg!(target_os = "macos") { Phrase::SignedOutMac } else { Phrase::SignedOutServer })
            }
            _ if text.is_empty() => Words::new(Phrase::Error),
            _ => Words::with(Phrase::ErrorWith, &one_line(text, MAX_BODY_CHARS)),
        },
    };
    Some(words.map(|s| cut(s, MAX_FINISHED_CHARS)))
}

/// At most `max` characters, with an ellipsis when cut; lines kept.
fn cut(text: &str, max: usize) -> String {
    let text = text.trim();
    if text.chars().count() <= max {
        return text.to_string();
    }
    format!("{}…", text.chars().take(max - 1).collect::<String>().trim_end())
}

/// The first line, at most `max` characters, with an ellipsis when cut.
fn one_line(text: &str, max: usize) -> String {
    let line = text.lines().map(str::trim).find(|l| !l.is_empty()).unwrap_or_default();
    if line.chars().count() <= max {
        return line.to_string();
    }
    format!("{}…", line.chars().take(max - 1).collect::<String>().trim_end())
}

/// The push as APNs takes it: what it says, in the phone's language, grouped by session, and which
/// Mac and session it opens.
fn payload(host: &str, alert: &Alert, target: &PushTarget) -> Value {
    json!({
        "aps": {
            "alert": { "title": alert.title, "body": alert.body.for_target(target) },
            "sound": "default",
            "thread-id": alert.session,
        },
        "host": host,
        "session": alert.session,
    })
}

/// At most 64 bytes, as APNs wants.
fn collapse_id(session: &str) -> String {
    session.chars().take(64).collect()
}

/// The phone's key for this machine, from its base64.
fn phone_key(text: &str) -> Result<[u8; 32]> {
    let bytes = data_encoding::BASE64.decode(text.as_bytes()).context("the push key is not base64")?;
    bytes.try_into().map_err(|_| anyhow!("the push key is not 32 bytes"))
}

/// What a push says, sealed for the phone: ChaCha20-Poly1305, `nonce | ciphertext | tag` in
/// base64, which CryptoKit opens as `ChaChaPoly.SealedBox(combined:)`.
fn seal(key: &[u8; 32], words: &[u8], nonce: [u8; 12]) -> String {
    use ring::aead::{Aad, CHACHA20_POLY1305, LessSafeKey, Nonce, UnboundKey};
    let key = LessSafeKey::new(UnboundKey::new(&CHACHA20_POLY1305, key).expect("a 32-byte key"));
    let mut sealed = words.to_vec();
    key.seal_in_place_append_tag(Nonce::assume_unique_for_key(nonce), Aad::empty(), &mut sealed).expect("sealing");
    let mut out = nonce.to_vec();
    out.extend_from_slice(&sealed);
    data_encoding::BASE64.encode(&out)
}

fn random_nonce() -> [u8; 12] {
    let mut nonce = [0u8; 12];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut nonce).expect("the system's random numbers");
    nonce
}

/// The same for every push of a session, and nothing a relay could tell the session by.
fn hidden_collapse_id(key: &[u8; 32], session: &str) -> String {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    context.update(key);
    context.update(session.as_bytes());
    data_encoding::HEXLOWER.encode(&context.finish().as_ref()[..16])
}

fn short(id: &str) -> &str {
    &id[..id.len().min(10)]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ask(tool: &str, input: Value) -> PermissionAsk {
        let call = crate::agents::claude::tool(tool, &input);
        PermissionAsk {
            request_id: "r".into(),
            ask: crate::agents::claude::ask(&call),
            tool: call,
            tool_name: tool.into(),
            input,
            tool_use_id: None,
            description: None,
            parent_call: None,
            asked_at_ms: 0,
        }
    }

    #[test]
    fn says_what_the_session_waits_for() {
        let words = |tool: &str, input: Value| waiting_text(&ask(tool, input));
        let en = |tool: &str, input: Value| words(tool, input).get(Lang::En).to_string();
        assert_eq!(en("Bash", json!({"command": "npm test\nnpm run lint"})), "Allow the command: npm test");
        assert_eq!(en("Edit", json!({"file_path": "/a/b/LocalStore.swift"})), "Allow the edit to LocalStore.swift");
        assert_eq!(
            en("AskUserQuestion", json!({"questions": [{"question": "Which model?", "options": []}]})),
            "Asks: Which model?"
        );
        assert_eq!(en("ExitPlanMode", json!({"plan": "…"})), "A plan waits for approval");
        assert_eq!(en("mcp__github__create_issue", json!({})), "Allow github · create_issue");
        assert_eq!(
            words("Bash", json!({"command": "npm test"})).get(Lang::Ru),
            "Разрешить команду: npm test",
            "the value goes into every language's phrase"
        );
        let long = words("Bash", json!({"command": "x".repeat(500)}));
        for lang in Lang::ALL {
            let text = long.get(lang);
            assert!(text.ends_with('…') && text.chars().count() <= MAX_BODY_CHARS, "{text}");
        }
    }

    #[test]
    fn says_how_the_turn_ended() {
        let step = |recap: &str, ask: Option<&str>| Ending::NextStep { recap: recap.into(), ask: ask.map(Into::into) };
        let en = |ending: &Ending| finished_text(ending).unwrap().get(Lang::En).to_string();
        assert_eq!(en(&step("Fixed the crash.", Some("Commit?"))), "Done. Commit?\nFixed the crash.");
        assert_eq!(en(&step("Fixed the crash.", None)), "Done. Fixed the crash.");
        assert_eq!(en(&step("", Some("Commit?"))), "Done. Commit?");
        assert_eq!(en(&Ending::Said("**Done**, see `a.rs`".into())), "Done. Done, see a.rs");
        assert_eq!(en(&Ending::Said(String::new())), "Done");
        assert_eq!(finished_text(&step("Fixed the crash.", None)).unwrap().get(Lang::Ru), "Готово. Fixed the crash.");
        let failed = |kind: &str, text: &str| Ending::Failed { kind: kind.into(), text: text.into() };
        assert_eq!(en(&failed("rate_limit", "You've hit your limit")), "Stopped: the limit ran out");
        assert_eq!(en(&failed("server_error", "API Error: 529\nOverloaded")), "Stopped by an error: API Error: 529");
        assert_eq!(finished_text(&Ending::Interrupted), None);
        let long = finished_text(&Ending::Said("word ".repeat(100))).unwrap();
        for lang in Lang::ALL {
            let text = long.get(lang);
            assert!(text.ends_with('…') && text.chars().count() <= MAX_FINISHED_CHARS, "{text}");
        }
    }

    #[test]
    fn speaks_the_phones_language() {
        let target = |language: Option<&str>| PushTarget {
            token: "1".into(),
            topic: "t".into(),
            team: "T".into(),
            sandbox: false,
            finished: None,
            relay: None,
            language: language.map(Into::into),
        };
        let words = Words::new(Phrase::Done);
        assert_eq!(words.for_target(&target(Some("ru"))), "Готово");
        assert_eq!(words.for_target(&target(Some("ru-RU"))), "Готово");
        assert_eq!(words.for_target(&target(Some("en-GB"))), "Done");
        assert_eq!(words.for_target(&target(Some("pt-BR"))), Phrase::Done.text(Lang::PtBr));
        assert_eq!(words.for_target(&target(Some("zh-Hant"))), Phrase::Done.text(Lang::ZhHant));
        assert_eq!(words.for_target(&target(Some("zh-Hans"))), Phrase::Done.text(Lang::ZhHans));
        assert_ne!(
            Phrase::TestServer.text(Lang::ZhHans),
            Phrase::TestServer.text(Lang::ZhHant),
            "two scripts, two vocabularies"
        );
        assert_eq!(words.for_target(&target(Some("sv"))), "Done", "a language the app doesn't speak");
        assert_eq!(words.for_target(&target(None)), "Done", "an app from before the field");
    }

    #[test]
    fn finished_turns_go_to_the_phones_that_asked() {
        let target = |token: &str, finished: Option<bool>| PushTarget {
            token: token.into(),
            topic: "t".into(),
            team: "T".into(),
            sandbox: true,
            finished,
            relay: None,
            language: None,
        };
        let targets = vec![
            ("a".into(), target("1", Some(true))),
            ("b".into(), target("2", Some(false))),
            ("c".into(), target("3", None)),
        ];
        let names = |kind| wanting(targets.clone(), kind).into_iter().map(|(id, _)| id).collect::<Vec<String>>();
        assert_eq!(names(Kind::Decision), ["a", "b", "c"]);
        assert_eq!(names(Kind::Test), ["a", "b", "c"]);
        assert_eq!(names(Kind::Finished), ["a"]);
    }

    #[test]
    fn reads_the_idle_time() {
        let out = "+-o IOHIDSystem  <class IOHIDSystem>\n    {\n      \"HIDIdleTime\" = 703790750\n    }\n";
        assert_eq!(parse_idle(out), Some(Duration::from_nanos(703_790_750)));
        assert_eq!(parse_idle("nothing"), None);
    }

    #[test]
    fn the_payload_opens_the_session() {
        let alert = Alert {
            title: "aeon".into(),
            body: Words::with(Phrase::AllowCommand, "ls"),
            session: "abc".into(),
            kind: Kind::Decision,
        };
        let russian = PushTarget {
            token: "1".into(),
            topic: "t".into(),
            team: "T".into(),
            sandbox: false,
            finished: None,
            relay: None,
            language: Some("ru".into()),
        };
        let p = payload("host1", &alert, &russian);
        assert_eq!(p["aps"]["alert"]["body"], "Разрешить команду: ls");
        assert_eq!(p["aps"]["alert"]["title"], "aeon");
        assert_eq!(p["aps"]["thread-id"], "abc");
        assert_eq!(p["host"], "host1");
        assert_eq!(p["session"], "abc");
    }

    /// What the phone does with a sealed push: CryptoKit's `ChaChaPoly.open`.
    fn open(key: &[u8; 32], sealed: &str) -> Value {
        use ring::aead::{Aad, CHACHA20_POLY1305, LessSafeKey, Nonce, UnboundKey};
        let bytes = data_encoding::BASE64.decode(sealed.as_bytes()).unwrap();
        let (nonce, rest) = bytes.split_at(12);
        let mut rest = rest.to_vec();
        let key = LessSafeKey::new(UnboundKey::new(&CHACHA20_POLY1305, key).unwrap());
        let words =
            key.open_in_place(Nonce::try_assume_unique_for_key(nonce).unwrap(), Aad::empty(), &mut rest).unwrap();
        serde_json::from_slice(words).unwrap()
    }

    #[test]
    fn seals_as_cryptokit_opens() {
        // Sealed by Python's `cryptography` (ChaCha20Poly1305), for the phone's tests to open too.
        let words = r#"{"body":"Готово","session":"s1","title":"aeon"}"#;
        let expected = "JCQkJCQkJCQkJCQknyXnYY+nepKnuxtbWsafSEEZ+2EYAXgVpV/7WR4H3PNozhGUgQugNoKH7IR4hmnuum/7DVDSmmivQaPW8zqPgaOKH52K";
        assert_eq!(seal(&[0x42; 32], words.as_bytes(), [0x24; 12]), expected);
        assert_eq!(open(&[0x42; 32], expected)["body"], "Готово");
    }

    #[test]
    fn a_session_collapses_the_same_and_unreadably() {
        let (key, other) = ([1u8; 32], [2u8; 32]);
        let id = hidden_collapse_id(&key, "6f1c2a9e-session");
        assert_eq!(id, hidden_collapse_id(&key, "6f1c2a9e-session"));
        assert_ne!(id, hidden_collapse_id(&key, "another"));
        assert_ne!(id, hidden_collapse_id(&other, "6f1c2a9e-session"));
        assert_eq!(id.len(), 32);
    }

    #[test]
    fn checks_where_the_phone_says_to_push() {
        let direct = PushTarget {
            token: "ab12".into(),
            topic: "tech.app".into(),
            team: "TEAM".into(),
            sandbox: false,
            finished: None,
            relay: None,
            language: None,
        };
        check_target(&direct).unwrap();
        assert!(check_target(&PushTarget { token: String::new(), ..direct.clone() }).is_err());
        let key = data_encoding::BASE64.encode(&[7u8; 32]);
        let relayed = |url: &str, handle: &str, key: &str| PushTarget {
            relay: Some(PushRelay { url: url.into(), handle: handle.into(), key: key.into() }),
            ..PushTarget { token: String::new(), topic: String::new(), team: String::new(), ..direct.clone() }
        };
        check_target(&relayed("https://push.example", "hd", &key)).unwrap();
        check_target(&relayed("http://127.0.0.1:8470", "hd", &key)).unwrap();
        assert!(check_target(&relayed("http://push.example", "hd", &key)).is_err(), "plain HTTP");
        assert!(check_target(&relayed("http://127.0.0.1.example:80", "hd", &key)).is_err());
        assert!(check_target(&relayed("https://push.example", "", &key)).is_err());
        assert!(check_target(&relayed("https://push.example", "hd", "c2hvcnQ=")).is_err(), "not 32 bytes");
    }

    #[tokio::test]
    async fn pushes_through_the_relay_with_words_only_the_phone_reads() {
        use aeon_push::testing;
        let apns = testing::FakeApns::start().await;
        let relay = testing::serve(testing::relay(&apns)).await;
        let secret = SecretKey::generate();
        let host = secret.public().to_string();
        let token = "ab".repeat(32);
        // The phone registers its token with the relay for this machine.
        let client = aeon_apns::client().unwrap();
        let register = async || {
            let response = client
                .post(format!("{relay}/v1/register"))
                .body(json!({"token": token, "hosts": [host]}).to_string())
                .send()
                .await
                .unwrap();
            let registered: aeon_proto::push::Registered =
                serde_json::from_slice(&response.bytes().await.unwrap()).unwrap();
            registered.handles[0].handle.clone()
        };
        let key = [7u8; 32];
        let target = |handle: String| PushTarget {
            token: String::new(),
            topic: String::new(),
            team: String::new(),
            sandbox: false,
            finished: Some(true),
            relay: Some(PushRelay { url: relay.clone(), handle, key: data_encoding::BASE64.encode(&key) }),
            language: Some("ru".into()),
        };
        let home = std::env::temp_dir().join(format!("aeond-push-{}", std::process::id()));
        let pusher = Pusher::new(&home, secret).unwrap();
        let alert = Alert {
            title: "Почини падение".into(),
            body: Words::with(Phrase::AllowCommand, "ls"),
            session: "abc".into(),
            kind: Kind::Decision,
        };

        let target = target(register().await);
        check_target(&target).unwrap();
        pusher.send_one(None, &target, &host, &alert).await.unwrap();
        let received = apns.received();
        let got = &received[0];
        assert_eq!(got.path, format!("/3/device/{token}"));
        assert_eq!(got.headers["apns-collapse-id"], hidden_collapse_id(&key, "abc"));
        assert_eq!(got.body["host"], host);
        // The relay's own words, which the phone finds in its app by their key, in its language.
        assert_eq!(got.body["aps"]["alert"]["loc-key"], "push.decision");
        assert!(!got.body.to_string().contains("Разрешить") && !got.body.to_string().contains("Почини"));
        assert_eq!(
            open(&key, got.body["sealed"].as_str().unwrap()),
            json!({"title": "Почини падение", "body": "Разрешить команду: ls", "session": "abc"})
        );

        // APNs says the phone's token is gone: so does the relay, and the Mac forgets it.
        apns.answer(410, "Unregistered");
        assert!(matches!(pusher.send_one(None, &target, &host, &alert).await, Err(Unsent::Gone(_))));
        apns.answer(200, "");

        // Another machine with this machine's handle gets nowhere.
        let target = PushTarget {
            relay: Some(PushRelay { handle: register().await, ..target.relay.clone().unwrap() }),
            ..target
        };
        let thief = Pusher::new(&home, SecretKey::generate()).unwrap();
        let Err(Unsent::Failed(e)) = thief.send_one(None, &target, &host, &alert).await else {
            panic!("the relay took another machine's push")
        };
        assert!(e.to_string().contains("401"), "{e:#}");
        pusher.send_one(None, &target, &host, &alert).await.unwrap();
    }
}
