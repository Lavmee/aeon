//! Push notifications to paired phones, sent to Apple's push service (APNs) straight from this Mac,
//! with no server of ours between. They tell of a session that waits for a decision (a permission,
//! Claude's question, a plan) while nobody uses the Mac: then the daemon holds the decision for a
//! phone, as it does while a phone has the session open, and the push brings the phone to it.
//! A phone that asks for them also hears when Claude finishes a turn nobody sees: in a session
//! open on the Mac while nobody uses it, or in one this daemon runs for a phone, which the Mac
//! doesn't show at all.
//!
//! The pushes are signed with the developer's own key, `AuthKey_<key id>.p8` from their Apple
//! developer account, put in the daemon's home. The phone tells its app, team and token
//! (`Request::SetPush`). Without the key, or without a phone that asked, there are no pushes and
//! the Mac shows its dialogs as before.
//!
//! On a Linux server the same holds, with the terminals in place of the keyboard: nobody typing
//! in one for two minutes, or none open, and the server is left alone.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use aeon_proto::PushTarget;
use serde_json::{Value, json};
use tokio::sync::broadcast::error::RecvError;

use crate::desktop::{DesktopEvent, PermissionAsk};
use crate::ending::{self, Ending};
use crate::index::FileStat;
use crate::run::RunNews;
use crate::server::Daemon;
use crate::sessions;

/// Nobody touched the keyboard or the mouse (on a server: typed in a terminal) for this long:
/// the Mac is left alone.
const IDLE_AFTER: Duration = Duration::from_secs(120);
/// How often the Mac is looked at.
const CHECK_EVERY: Duration = Duration::from_secs(10);
/// APNs takes a token for up to an hour; a new one is made well before.
const TOKEN_LIFE: Duration = Duration::from_secs(45 * 60);
/// A push's words, at most.
const MAX_BODY_CHARS: usize = 180;
/// A finished turn's push, with the recap or Claude's last words, at most.
const MAX_FINISHED_CHARS: usize = 280;
/// A turn's last records reach the transcript a moment after it ends.
const SETTLE: Duration = Duration::from_millis(1500);

pub struct Pusher {
    home: PathBuf,
    client: reqwest::Client,
    /// The signed token, with what it was made for: the team and the key.
    bearer: Mutex<Option<Bearer>>,
}

struct Bearer {
    team: String,
    key_id: String,
    token: String,
    made: Instant,
}

/// What a push says, and the session it opens.
#[derive(Debug, Clone, PartialEq)]
pub struct Alert {
    pub title: String,
    pub body: String,
    pub session: String,
    pub kind: Kind,
}

/// What a push is about: every phone that takes pushes hears of decisions, only those that asked
/// of finished turns.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Decision,
    Finished,
}

impl Pusher {
    pub fn new(home: &Path) -> Result<Self> {
        // Claude Code's pushes go to Apple over HTTP/2, with the system's own trusted roots.
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = reqwest::Client::builder().timeout(Duration::from_secs(15)).build().context("building the push client")?;
        Ok(Self { home: home.to_path_buf(), client, bearer: Mutex::new(None) })
    }

    /// The signing key in the home, `AuthKey_<key id>.p8`, with its id.
    fn key(&self) -> Option<(String, PathBuf)> {
        std::fs::read_dir(&self.home).ok()?.flatten().find_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            let id = name.strip_prefix("AuthKey_")?.strip_suffix(".p8")?;
            (!id.is_empty()).then(|| (id.to_string(), entry.path()))
        })
    }

    /// Pushes can go: there is a key to sign them, and a phone to take them.
    pub fn ready(&self, daemon: &Daemon) -> bool {
        self.key().is_some() && !daemon.store.push_targets().is_empty()
    }

    /// Sends the alert to every phone that takes pushes of its kind; forgets a token APNs no
    /// longer knows.
    pub async fn send(&self, daemon: &Daemon, host: &str, alert: &Alert) {
        let Some((key_id, key_path)) = self.key() else { return };
        for (device, target) in wanting(daemon.store.push_targets(), alert.kind) {
            match self.send_one(&key_id, &key_path, &target, host, alert).await {
                Ok(()) => tracing::info!(device = %short(&device), session = %alert.session, "push sent"),
                Err(e) if e.to_string().contains("token is gone") => {
                    tracing::info!(device = %short(&device), "push token gone; forgotten");
                    let _ = daemon.store.forget_push_token(&target.token);
                }
                Err(e) => tracing::warn!(device = %short(&device), "push not sent: {e:#}"),
            }
        }
    }

    /// A push to one phone to show that pushes reach it, or why they don't.
    pub async fn test(&self, daemon: &Daemon, device: &str) -> Result<()> {
        let Some((key_id, key_path)) = self.key() else {
            bail!("no APNs key on the Mac: put AuthKey_<key id>.p8 in {}", self.home.display())
        };
        let Some((_, target)) = daemon.store.push_targets().into_iter().find(|(id, _)| id == device) else {
            bail!("this phone has not given the Mac its push token")
        };
        let alert = Alert {
            title: "Aeon".into(),
            body: if cfg!(target_os = "macos") { "Уведомления с этого Mac доходят" } else { "Уведомления с этого сервера доходят" }.into(),
            session: String::new(),
            kind: Kind::Decision,
        };
        let sent = self.send_one(&key_id, &key_path, &target, &daemon.endpoint_id, &alert).await;
        if let Err(e) = &sent
            && e.to_string().contains("token is gone")
        {
            let _ = daemon.store.forget_push_token(&target.token);
        }
        sent
    }

    async fn send_one(&self, key_id: &str, key_path: &Path, target: &PushTarget, host: &str, alert: &Alert) -> Result<()> {
        let bearer = self.bearer(&target.team, key_id, key_path)?;
        let server = if target.sandbox { "api.sandbox.push.apple.com" } else { "api.push.apple.com" };
        let response = self
            .client
            .post(format!("https://{server}/3/device/{}", target.token))
            .header("authorization", format!("bearer {bearer}"))
            .header("apns-topic", &target.topic)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10")
            // A newer push of the session takes the place of the older.
            .header("apns-collapse-id", collapse_id(if alert.session.is_empty() { "test" } else { &alert.session }))
            .body(payload(host, alert).to_string())
            .send()
            .await
            .context("reaching APNs")?;
        let status = response.status();
        if status.is_success() {
            return Ok(());
        }
        let reason = response.json_reason().await;
        if status.as_u16() == 410 || matches!(reason.as_str(), "BadDeviceToken" | "Unregistered" | "DeviceTokenNotForTopic") {
            bail!("token is gone ({status} {reason})");
        }
        if matches!(reason.as_str(), "ExpiredProviderToken" | "InvalidProviderToken") {
            *self.bearer.lock().unwrap() = None;
        }
        bail!("APNs answered {status} {reason}")
    }

    /// The signed token APNs takes (ES256, the key's id and the team), made again before it ages.
    fn bearer(&self, team: &str, key_id: &str, key_path: &Path) -> Result<String> {
        let mut kept = self.bearer.lock().unwrap();
        if let Some(b) = kept.as_ref()
            && b.team == team
            && b.key_id == key_id
            && b.made.elapsed() < TOKEN_LIFE
        {
            return Ok(b.token.clone());
        }
        let pem = std::fs::read_to_string(key_path).with_context(|| format!("reading {}", key_path.display()))?;
        let token = sign_token(&pem, team, key_id, crate::store::now_ms() / 1000)?;
        *kept = Some(Bearer { team: team.into(), key_id: key_id.into(), token: token.clone(), made: Instant::now() });
        Ok(token)
    }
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
                let away = idle.is_some_and(|idle| idle >= IDLE_AFTER) && pusher.ready(&daemon);
                daemon.desktop.set_away(away);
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
                    DesktopEvent::Permission { session, ask } => {
                        // A phone with the session open shows it already.
                        if !daemon.desktop.watched(session) {
                            let body = waiting_text(ask);
                            alert(&daemon, &pusher, &host, session.clone(), Kind::Decision, move |_| Some(body));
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
                            alert(&daemon, &pusher, &host, session, Kind::Decision, move |_| Some(body));
                        }
                    }
                    Err(RecvError::Lagged(_)) => continue,
                    Err(RecvError::Closed) => return,
                }
            }
        }
    }
}

/// A turn ended in a session no phone has open: a push says how, to the phones that asked.
fn finished(daemon: &Arc<Daemon>, pusher: &Arc<Pusher>, host: &str, session: &str) {
    if daemon.desktop.watched(session) || wanting(daemon.store.push_targets(), Kind::Finished).is_empty() {
        return;
    }
    let daemon_for_file = daemon.clone();
    alert(daemon, pusher, host, session.to_string(), Kind::Finished, move |session| {
        std::thread::sleep(SETTLE);
        let path = sessions::find_session_file(&daemon_for_file.projects_dir, session).ok()?;
        finished_text(&ending::last_turn(&path)?)
    });
}

/// Sends a push about the session, titled by its name, with the words `body` finds (off the
/// runtime: it may read the transcript); none when it finds none.
fn alert<F>(daemon: &Arc<Daemon>, pusher: &Arc<Pusher>, host: &str, session: String, kind: Kind, body: F)
where
    F: FnOnce(&str) -> Option<String> + Send + 'static,
{
    let (daemon, pusher, host) = (daemon.clone(), pusher.clone(), host.to_string());
    tokio::spawn(async move {
        let found = {
            let daemon = daemon.clone();
            let session = session.clone();
            tokio::task::spawn_blocking(move || body(&session).map(|body| (body, session_title(&daemon, &session)))).await
        };
        let Ok(Some((body, title))) = found else { return };
        let alert = Alert { title: title.unwrap_or_else(|| "Claude".into()), body, session, kind };
        pusher.send(&daemon, &host, &alert).await;
    });
}

/// The phones that take pushes of this kind.
fn wanting(targets: Vec<(String, PushTarget)>, kind: Kind) -> Vec<(String, PushTarget)> {
    targets.into_iter().filter(|(_, target)| kind == Kind::Decision || target.finished == Some(true)).collect()
}

/// How long since the keyboard or the mouse was last used; `None` when that can't be read.
#[cfg(target_os = "macos")]
fn idle_time() -> Option<Duration> {
    let out = std::process::Command::new("/usr/sbin/ioreg").args(["-c", "IOHIDSystem", "-r", "-d", "1", "-k", "HIDIdleTime"]).output().ok()?;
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
fn session_title(daemon: &Daemon, session: &str) -> Option<String> {
    let path = sessions::find_session_file(&daemon.projects_dir, session).ok()?;
    let meta = std::fs::metadata(&path).ok()?;
    let file = FileStat { path, modified: meta.modified().ok()?, len: meta.len() };
    let info = daemon.index.summary(&file).ok()??;
    let folder = info.cwd.as_deref().and_then(|c| Path::new(c).file_name()).map(|n| n.to_string_lossy().into_owned());
    info.title.or(info.last_prompt).or(folder).map(|t| one_line(&t, 80))
}

/// What the session waits for, in the phone's words: the question, the command, the file.
fn waiting_text(ask: &PermissionAsk) -> String {
    let input = &ask.input;
    let text = |key: &str| input.get(key).and_then(Value::as_str).map(|s| one_line(s, MAX_BODY_CHARS));
    let file = || {
        input.get("file_path").or_else(|| input.get("notebook_path")).and_then(Value::as_str).map(|p| {
            Path::new(p).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| p.to_string())
        })
    };
    let said = match ask.tool_name.as_str() {
        "AskUserQuestion" => input
            .pointer("/questions/0/question")
            .and_then(Value::as_str)
            .map(|q| format!("Спрашивает: {}", one_line(q, MAX_BODY_CHARS))),
        "ExitPlanMode" => Some("План ждёт утверждения".into()),
        "Bash" => text("command").map(|c| format!("Разрешить команду: {c}")),
        "Edit" | "MultiEdit" | "Write" | "NotebookEdit" => file().map(|f| format!("Разрешить правку {f}")),
        "WebFetch" => text("url").map(|u| format!("Разрешить открыть {u}")),
        _ => None,
    };
    let said = said.unwrap_or_else(|| format!("Разрешить {}", tool_name(&ask.tool_name)));
    one_line(&said, MAX_BODY_CHARS)
}

/// How the turn ended, in the phone's words: `Готово.` with Claude's question and recap, or its
/// last words; `Остановлено…` with why. None for a turn someone stopped: they know.
fn finished_text(ending: &Ending) -> Option<String> {
    let text = match ending {
        Ending::Interrupted => return None,
        Ending::NextStep { recap, ask: Some(ask) } if recap.is_empty() => format!("Готово. {ask}"),
        Ending::NextStep { recap, ask: Some(ask) } => format!("Готово. {ask}\n{recap}"),
        Ending::NextStep { recap, ask: None } => format!("Готово. {recap}"),
        Ending::Said(text) if text.is_empty() => "Готово".into(),
        Ending::Said(text) => format!("Готово. {}", ending::plain(text)),
        Ending::Failed { kind, text } => match kind.as_str() {
            "rate_limit" => "Остановлено: кончился лимит".into(),
            "authentication_failed" => format!("Остановлено: Claude {} не вошёл в аккаунт", crate::HERE),
            _ if text.is_empty() => "Остановлено с ошибкой".into(),
            _ => format!("Остановлено с ошибкой: {}", one_line(text, MAX_BODY_CHARS)),
        },
    };
    Some(cut(&text, MAX_FINISHED_CHARS))
}

/// At most `max` characters, with an ellipsis when cut; lines kept.
fn cut(text: &str, max: usize) -> String {
    let text = text.trim();
    if text.chars().count() <= max {
        return text.to_string();
    }
    format!("{}…", text.chars().take(max - 1).collect::<String>().trim_end())
}

/// `mcp__github__create_issue` → `github · create_issue`.
fn tool_name(tool: &str) -> String {
    match tool.strip_prefix("mcp__") {
        Some(rest) => rest.splitn(2, "__").collect::<Vec<_>>().join(" · "),
        None => tool.to_string(),
    }
}

/// The first line, at most `max` characters, with an ellipsis when cut.
fn one_line(text: &str, max: usize) -> String {
    let line = text.lines().map(str::trim).find(|l| !l.is_empty()).unwrap_or_default();
    if line.chars().count() <= max {
        return line.to_string();
    }
    format!("{}…", line.chars().take(max - 1).collect::<String>().trim_end())
}

/// The push as APNs takes it: what it says, grouped by session, and which Mac and session it opens.
fn payload(host: &str, alert: &Alert) -> Value {
    json!({
        "aps": {
            "alert": { "title": alert.title, "body": alert.body },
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

/// A JSON Web Token for APNs, signed with the team's key: `{"alg":"ES256","kid":…}.{"iss":team,"iat":…}`.
fn sign_token(pem: &str, team: &str, key_id: &str, now_secs: u64) -> Result<String> {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};
    let b64: String = pem.lines().filter(|l| !l.starts_with("-----")).map(str::trim).collect();
    let der = data_encoding::BASE64.decode(b64.as_bytes()).context("the key is not base64 PEM")?;
    let rng = ring::rand::SystemRandom::new();
    let key = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &rng).map_err(|e| anyhow::anyhow!("not a P-256 key: {e}"))?;
    let url = |bytes: &[u8]| data_encoding::BASE64URL_NOPAD.encode(bytes);
    let header = url(json!({ "alg": "ES256", "kid": key_id }).to_string().as_bytes());
    let claims = url(json!({ "iss": team, "iat": now_secs }).to_string().as_bytes());
    let message = format!("{header}.{claims}");
    let signature = key.sign(&rng, message.as_bytes()).map_err(|_| anyhow::anyhow!("signing failed"))?;
    Ok(format!("{message}.{}", url(signature.as_ref())))
}

fn short(id: &str) -> &str {
    &id[..id.len().min(10)]
}

trait ReasonExt {
    /// APNs says why it refused in `{"reason": "BadDeviceToken"}`.
    async fn json_reason(self) -> String;
}

impl ReasonExt for reqwest::Response {
    async fn json_reason(self) -> String {
        self.bytes()
            .await
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .and_then(|v| v.get("reason").and_then(Value::as_str).map(str::to_string))
            .unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ask(tool: &str, input: Value) -> PermissionAsk {
        PermissionAsk { request_id: "r".into(), tool_name: tool.into(), input, tool_use_id: None }
    }

    #[test]
    fn says_what_the_session_waits_for() {
        assert_eq!(waiting_text(&ask("Bash", json!({"command": "npm test\nnpm run lint"}))), "Разрешить команду: npm test");
        assert_eq!(waiting_text(&ask("Edit", json!({"file_path": "/a/b/LocalStore.swift"}))), "Разрешить правку LocalStore.swift");
        assert_eq!(
            waiting_text(&ask("AskUserQuestion", json!({"questions": [{"question": "Какую модель ставить?", "options": []}]}))),
            "Спрашивает: Какую модель ставить?"
        );
        assert_eq!(waiting_text(&ask("ExitPlanMode", json!({"plan": "…"}))), "План ждёт утверждения");
        assert_eq!(waiting_text(&ask("mcp__github__create_issue", json!({}))), "Разрешить github · create_issue");
        let long = waiting_text(&ask("Bash", json!({"command": "x".repeat(500)})));
        assert!(long.ends_with('…') && long.chars().count() <= MAX_BODY_CHARS, "{long}");
    }

    #[test]
    fn says_how_the_turn_ended() {
        let step = |recap: &str, ask: Option<&str>| Ending::NextStep { recap: recap.into(), ask: ask.map(Into::into) };
        assert_eq!(finished_text(&step("Fixed the crash.", Some("Commit?"))).unwrap(), "Готово. Commit?\nFixed the crash.");
        assert_eq!(finished_text(&step("Fixed the crash.", None)).unwrap(), "Готово. Fixed the crash.");
        assert_eq!(finished_text(&step("", Some("Commit?"))).unwrap(), "Готово. Commit?");
        assert_eq!(finished_text(&Ending::Said("**Готово**, см. `a.rs`".into())).unwrap(), "Готово. Готово, см. a.rs");
        assert_eq!(finished_text(&Ending::Said(String::new())).unwrap(), "Готово");
        let failed = |kind: &str, text: &str| Ending::Failed { kind: kind.into(), text: text.into() };
        assert_eq!(finished_text(&failed("rate_limit", "You've hit your limit")).unwrap(), "Остановлено: кончился лимит");
        assert_eq!(finished_text(&failed("server_error", "API Error: 529\nOverloaded")).unwrap(), "Остановлено с ошибкой: API Error: 529");
        assert_eq!(finished_text(&Ending::Interrupted), None);
        let long = finished_text(&Ending::Said("слово ".repeat(100))).unwrap();
        assert!(long.ends_with('…') && long.chars().count() <= MAX_FINISHED_CHARS, "{long}");
    }

    #[test]
    fn finished_turns_go_to_the_phones_that_asked() {
        let target = |token: &str, finished: Option<bool>| PushTarget {
            token: token.into(),
            topic: "t".into(),
            team: "T".into(),
            sandbox: true,
            finished,
        };
        let targets = vec![("a".into(), target("1", Some(true))), ("b".into(), target("2", Some(false))), ("c".into(), target("3", None))];
        let names = |kind| wanting(targets.clone(), kind).into_iter().map(|(id, _)| id).collect::<Vec<String>>();
        assert_eq!(names(Kind::Decision), ["a", "b", "c"]);
        assert_eq!(names(Kind::Finished), ["a"]);
    }

    #[test]
    fn reads_the_idle_time() {
        let out = "+-o IOHIDSystem  <class IOHIDSystem>\n    {\n      \"HIDIdleTime\" = 703790750\n    }\n";
        assert_eq!(parse_idle(out), Some(Duration::from_nanos(703_790_750)));
        assert_eq!(parse_idle("nothing"), None);
    }

    #[test]
    fn signs_a_token_apns_reads() {
        use ring::signature::{ECDSA_P256_SHA256_FIXED, ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair, UnparsedPublicKey};
        let rng = ring::rand::SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
        let body = data_encoding::BASE64.encode(pkcs8.as_ref());
        let pem = format!("-----BEGIN PRIVATE KEY-----\n{}\n{}\n-----END PRIVATE KEY-----\n", &body[..64], &body[64..]);
        let token = sign_token(&pem, "TEAM123456", "KEY1234567", 1_800_000_000).unwrap();
        let parts: Vec<&str> = token.split('.').collect();
        assert_eq!(parts.len(), 3);
        let decode = |s: &str| data_encoding::BASE64URL_NOPAD.decode(s.as_bytes()).unwrap();
        let header: Value = serde_json::from_slice(&decode(parts[0])).unwrap();
        let claims: Value = serde_json::from_slice(&decode(parts[1])).unwrap();
        assert_eq!(header, json!({"alg": "ES256", "kid": "KEY1234567"}));
        assert_eq!(claims, json!({"iss": "TEAM123456", "iat": 1_800_000_000u64}));
        let key = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap();
        let public = UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, key.public_key().as_ref().to_vec());
        public.verify(format!("{}.{}", parts[0], parts[1]).as_bytes(), &decode(parts[2])).unwrap();
    }

    #[test]
    fn the_payload_opens_the_session() {
        let alert = Alert { title: "aeon".into(), body: "Разрешить команду: ls".into(), session: "abc".into(), kind: Kind::Decision };
        let p = payload("host1", &alert);
        assert_eq!(p["aps"]["alert"]["title"], "aeon");
        assert_eq!(p["aps"]["thread-id"], "abc");
        assert_eq!(p["host"], "host1");
        assert_eq!(p["session"], "abc");
    }
}
