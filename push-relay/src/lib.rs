//! `aeon-push`: the push relay for the Aeon app from the App Store. Its developer runs it with
//! their APNs key, which no Mac has; Macs ask it for pushes to their phones. The API and why it
//! is shaped so are in `aeon_proto::push`: a Mac reaches only the phones that gave it a handle,
//! with words only the phone can read, and only so often.
//!
//! Its home holds the APNs key (`AuthKey_<key id>.p8`), its own key for handles (`handle.key`,
//! made at the first start; a new one voids every handle, and phones register again) and the
//! revocations (`revoked.json`). It speaks plain HTTP: TLS is a proxy's in front of it.

mod handle;
mod limits;
#[cfg(any(test, feature = "testing"))]
pub mod testing;

use std::collections::HashMap;
use std::convert::Infallible;
use std::net::IpAddr;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use aeon_apns::{Apns, Push};
use aeon_proto::push::{
    Failure, HANDLE_DAYS, Handle, Kind, MAX_HOSTS, MAX_SEALED, Notify, Register, Registered, Revoke, SIGNATURE_HEADER,
};
use anyhow::{Context, Result, bail};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::body::Incoming;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{HeaderMap, Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio::sync::Semaphore;

use handle::{Contents, Sealer};
use limits::Limits;

/// A request's body, at most: a `Notify` is under 4 KB.
const MAX_BODY: usize = 8 * 1024;
/// A request has this long to come whole; then its connection is closed.
const READ_TIMEOUT: Duration = Duration::from_secs(10);
/// Connections open at once, at most.
const MAX_CONNECTIONS: usize = 1024;
/// How far a Mac's clock may be from the relay's: a signed request is taken only this long.
const CLOCK_SKEW_SECS: u64 = 10 * 60;
/// A token APNs said is gone is refused without asking APNs again, for this long or until its
/// phone registers it again.
const DEAD_FOR: Duration = Duration::from_secs(7 * 24 * 3600);
const MAX_DEAD: usize = 100_000;
/// Revocations kept at most. Anyone can make handles to revoke, so they must end somewhere; past
/// it new ones are refused rather than old ones dropped, which would bring revoked handles back.
const MAX_REVOKED: usize = 100_000;
const HANDLE_MS: u64 = HANDLE_DAYS * 24 * 3600 * 1000;

pub struct Config {
    pub home: PathBuf,
    /// The developer team whose key signs the pushes.
    pub team: String,
    /// The app's bundle id: the only app the pushes go to.
    pub topic: String,
    /// The header a proxy in front puts the client's address in (`cf-connecting-ip`,
    /// `x-forwarded-for`); without one, the connection's address.
    pub client_ip_header: Option<String>,
    /// Pushes go here instead of Apple's servers: a test's.
    pub apns_server: Option<String>,
}

pub struct Relay {
    config: Config,
    key: aeon_apns::Key,
    apns: Apns,
    sealer: Sealer,
    limits: Mutex<Limits>,
    /// When each phone and Mac's handles were last revoked, by the hash of the token and the Mac.
    revoked: Mutex<HashMap<String, u64>>,
    /// Tokens APNs said are gone, by their hash, and since when.
    dead: Mutex<HashMap<[u8; 32], Instant>>,
}

/// A status and the JSON that goes with it.
type Answer = (StatusCode, Value);

fn fail(status: StatusCode, error: impl Into<String>) -> Answer {
    (status, serde_json::to_value(Failure { error: error.into() }).expect("plain JSON"))
}

impl Relay {
    pub fn open(config: Config) -> Result<Self> {
        let home = &config.home;
        std::fs::create_dir_all(home).with_context(|| format!("making {}", home.display()))?;
        let Some(key) = aeon_apns::Key::find(home) else {
            bail!("no APNs key: put AuthKey_<key id>.p8 in {}", home.display())
        };
        let secret = handle_secret(&home.join("handle.key"))?;
        let revoked = match std::fs::read(home.join("revoked.json")) {
            Ok(bytes) => serde_json::from_slice(&bytes).context("reading revoked.json")?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => HashMap::new(),
            Err(e) => return Err(e).context("reading revoked.json"),
        };
        let mut apns = Apns::new(aeon_apns::client()?);
        if let Some(server) = &config.apns_server {
            apns = apns.with_server(server.clone());
        }
        Ok(Self {
            key,
            apns,
            sealer: Sealer::new(&secret),
            limits: Mutex::default(),
            revoked: Mutex::new(revoked),
            dead: Mutex::default(),
            config,
        })
    }

    /// Handles of the phone's token for each Mac.
    pub fn register(&self, body: &[u8]) -> Answer {
        let request: Register = match serde_json::from_slice(body) {
            Ok(r) => r,
            Err(e) => return fail(StatusCode::BAD_REQUEST, format!("bad request: {e}")),
        };
        let Some(token) = hex(&request.token).filter(|t| handle::TOKEN_BYTES.contains(&t.len())) else {
            return fail(StatusCode::BAD_REQUEST, "the token is not a device token in hex");
        };
        if request.hosts.is_empty() || request.hosts.len() > MAX_HOSTS {
            return fail(StatusCode::BAD_REQUEST, format!("from 1 to {MAX_HOSTS} hosts"));
        }
        let mut hosts = Vec::with_capacity(request.hosts.len());
        for host in &request.hosts {
            match hex(host).and_then(|h| <[u8; 32]>::try_from(h).ok()) {
                Some(id) => hosts.push(id),
                None => return fail(StatusCode::BAD_REQUEST, format!("{host} is not an endpoint id")),
            }
        }
        // The phone has it from iOS just now: whatever APNs said of it before is past.
        self.dead.lock().unwrap().remove(&digest(&[&token]));
        let issued_ms = now_ms();
        let handles = request
            .hosts
            .iter()
            .zip(hosts)
            .map(|(name, host)| Handle {
                host: name.to_ascii_lowercase(),
                handle: self.sealer.seal(&Contents { issued_ms, sandbox: request.sandbox, host, token: token.clone() }),
            })
            .collect();
        tracing::info!(hosts = request.hosts.len(), "registered");
        let registered = Registered { handles, expires: (issued_ms + HANDLE_MS) / 1000 };
        (StatusCode::OK, serde_json::to_value(registered).expect("plain JSON"))
    }

    /// A Mac's push, if the handle is for it, its signature holds, and nobody is over their share.
    pub async fn notify(&self, signature: Option<&str>, body: &[u8]) -> Answer {
        let request: Notify = match serde_json::from_slice(body) {
            Ok(r) => r,
            Err(e) => return fail(StatusCode::BAD_REQUEST, format!("bad request: {e}")),
        };
        let contents = match self.usable(&request.handle) {
            Ok(contents) => contents,
            Err(answer) => return answer,
        };
        // Only the Mac the phone gave the handle to signs for it.
        let signed = signature.and_then(|s| data_encoding::BASE64.decode(s.as_bytes()).ok()).is_some_and(|signature| {
            ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, &contents.host)
                .verify(body, &signature)
                .is_ok()
        });
        if !signed {
            return fail(StatusCode::UNAUTHORIZED, "the signature is not this Mac's");
        }
        if now_ms() / 1000 > request.at + CLOCK_SKEW_SECS || request.at > now_ms() / 1000 + CLOCK_SKEW_SECS {
            return fail(
                StatusCode::UNAUTHORIZED,
                "the request's time is too far from the relay's: is the Mac's clock right?",
            );
        }
        if request.sealed.is_empty()
            || request.sealed.len() > MAX_SEALED
            || data_encoding::BASE64.decode(request.sealed.as_bytes()).is_err()
        {
            return fail(StatusCode::BAD_REQUEST, format!("sealed must be base64, at most {MAX_SEALED} characters"));
        }
        if request.collapse.as_ref().is_some_and(|c| c.len() > 64 || !c.bytes().all(|b| b.is_ascii_graphic())) {
            return fail(StatusCode::BAD_REQUEST, "collapse is at most 64 visible ASCII characters");
        }
        let phone = digest(&[&contents.token]);
        if self.dead.lock().unwrap().get(&phone).is_some_and(|since| since.elapsed() < DEAD_FOR) {
            return fail(StatusCode::GONE, "the phone's token is gone");
        }
        let keys = [limits::Key::Phone(phone), limits::Key::Host(contents.host), limits::Key::All];
        if !self.limits.lock().unwrap().take(&keys, Instant::now()) {
            return fail(StatusCode::TOO_MANY_REQUESTS, "too many pushes; try later");
        }
        let host = data_encoding::HEXLOWER.encode(&contents.host);
        let token = data_encoding::HEXLOWER.encode(&contents.token);
        let payload = payload(request.kind, &host, &request.sealed);
        let push = Push {
            token: &token,
            topic: &self.config.topic,
            team: &self.config.team,
            sandbox: contents.sandbox,
            collapse: request.collapse.as_deref(),
            payload: &payload,
        };
        match self.apns.send(&self.key, &push).await {
            Ok(()) => {
                tracing::info!(host = &host[..10], kind = ?request.kind, "pushed");
                (StatusCode::OK, json!({}))
            }
            Err(aeon_apns::Error::Gone(reason)) => {
                tracing::info!(host = &host[..10], "token gone ({reason})");
                self.bury(phone);
                fail(StatusCode::GONE, format!("the phone's token is gone ({reason})"))
            }
            Err(e) => {
                tracing::warn!(host = &host[..10], "push not sent: {e}");
                fail(StatusCode::BAD_GATEWAY, e.to_string())
            }
        }
    }

    /// Stops the handle, and every one made before it for the same phone and Mac.
    pub fn revoke(&self, body: &[u8]) -> Answer {
        let request: Revoke = match serde_json::from_slice(body) {
            Ok(r) => r,
            Err(e) => return fail(StatusCode::BAD_REQUEST, format!("bad request: {e}")),
        };
        let Some(contents) = self.sealer.open(&request.handle) else {
            return fail(StatusCode::BAD_REQUEST, "not a handle of this relay's");
        };
        let now = now_ms();
        let mut revoked = self.revoked.lock().unwrap();
        // A revocation older than any handle can be is done with.
        revoked.retain(|_, at| *at + HANDLE_MS > now);
        let id = pair_id(&contents);
        if revoked.len() >= MAX_REVOKED && !revoked.contains_key(&id) {
            tracing::error!("{MAX_REVOKED} revocations kept: no room for more");
            return fail(StatusCode::SERVICE_UNAVAILABLE, "no room for more revocations");
        }
        revoked.insert(id, now);
        if let Err(e) =
            save(&self.config.home.join("revoked.json"), &serde_json::to_vec(&*revoked).expect("plain JSON"))
        {
            tracing::error!("revocation not saved: {e:#}");
            return fail(StatusCode::INTERNAL_SERVER_ERROR, "the revocation could not be saved");
        }
        (StatusCode::OK, json!({}))
    }

    /// What the handle holds, while it is good.
    fn usable(&self, handle: &str) -> Result<Contents, Answer> {
        let Some(contents) = self.sealer.open(handle) else {
            return Err(fail(StatusCode::GONE, "not a handle of this relay's"));
        };
        if contents.issued_ms + HANDLE_MS < now_ms() {
            return Err(fail(StatusCode::GONE, "the handle has expired"));
        }
        if self.revoked.lock().unwrap().get(&pair_id(&contents)).is_some_and(|at| *at >= contents.issued_ms) {
            return Err(fail(StatusCode::GONE, "the handle was revoked"));
        }
        Ok(contents)
    }

    fn bury(&self, phone: [u8; 32]) {
        let mut dead = self.dead.lock().unwrap();
        if dead.len() >= MAX_DEAD {
            dead.retain(|_, since| since.elapsed() < DEAD_FOR);
        }
        if dead.len() < MAX_DEAD {
            dead.insert(phone, Instant::now());
        }
    }

    async fn route(self: Arc<Self>, req: Request<Incoming>, peer: IpAddr) -> Response<Full<Bytes>> {
        let ip = limits::client(self.client_ip(req.headers()).unwrap_or(peer));
        let path = req.uri().path().to_string();
        let bucket = match (req.method(), path.as_str()) {
            (&Method::GET, "/health") => return reply((StatusCode::OK, json!({}))),
            (&Method::POST, "/v1/register" | "/v1/revoke") => limits::Key::Register(ip),
            (&Method::POST, "/v1/notify") => limits::Key::Notify(ip),
            _ => return reply(fail(StatusCode::NOT_FOUND, "not found")),
        };
        // Before anything is read: what comes too often costs nothing more.
        if !self.limits.lock().unwrap().take(&[bucket], Instant::now()) {
            return reply(fail(StatusCode::TOO_MANY_REQUESTS, "too many requests; try later"));
        }
        let signature = req.headers().get(SIGNATURE_HEADER).and_then(|v| v.to_str().ok()).map(str::to_string);
        let body = match tokio::time::timeout(READ_TIMEOUT, Limited::new(req.into_body(), MAX_BODY).collect()).await {
            Ok(Ok(collected)) => collected.to_bytes(),
            Ok(Err(_)) => return reply(fail(StatusCode::PAYLOAD_TOO_LARGE, "body too large")),
            Err(_) => return reply(fail(StatusCode::REQUEST_TIMEOUT, "body too slow")),
        };
        reply(match path.as_str() {
            "/v1/register" => self.register(&body),
            "/v1/revoke" => self.revoke(&body),
            _ => self.notify(signature.as_deref(), &body).await,
        })
    }

    fn client_ip(&self, headers: &HeaderMap) -> Option<IpAddr> {
        let value = headers.get(self.config.client_ip_header.as_deref()?)?.to_str().ok()?;
        // `x-forwarded-for: client, proxy1, proxy2`: the first is the client as the proxy saw it.
        value.split(',').next()?.trim().parse().ok()
    }
}

/// Takes connections until the listener fails.
pub async fn serve(listener: TcpListener, relay: Arc<Relay>) {
    let slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(accepted) => accepted,
            Err(e) => {
                // Out of file descriptors, most likely: it passes as connections close.
                tracing::warn!("accept: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            }
        };
        let Ok(slot) = slots.clone().try_acquire_owned() else { continue };
        let relay = relay.clone();
        tokio::spawn(async move {
            let service = service_fn(move |req| {
                let relay = relay.clone();
                async move { Ok::<_, Infallible>(relay.route(req, peer.ip()).await) }
            });
            let connection = http1::Builder::new()
                .timer(TokioTimer::new())
                .header_read_timeout(READ_TIMEOUT)
                .serve_connection(TokioIo::new(stream), service);
            if let Err(e) = connection.await {
                tracing::debug!("connection: {e}");
            }
            drop(slot);
        });
    }
}

/// The push as APNs takes it: words of the relay's own, which the phone replaces with the sealed
/// ones when it opens them, and the Mac it came from, as the handle says. The words are a key of
/// the app's String Catalog (`loc-key`): iOS shows them in the phone's language, which the relay
/// doesn't know.
fn payload(kind: Kind, host: &str, sealed: &str) -> Value {
    let words = match kind {
        Kind::Decision => "push.decision",
        Kind::Finished => "push.finished",
        Kind::Test => "push.test",
    };
    json!({
        "aps": {
            "alert": { "title": "Aeon", "loc-key": words },
            "sound": "default",
            "mutable-content": 1,
        },
        "host": host,
        "sealed": sealed,
    })
}

fn reply((status, value): Answer) -> Response<Full<Bytes>> {
    Response::builder()
        .status(status)
        .header("content-type", "application/json")
        .body(Full::new(Bytes::from(value.to_string())))
        .expect("static response parts")
}

/// The relay's key for handles, made the first time.
fn handle_secret(path: &Path) -> Result<[u8; 32]> {
    match std::fs::read(path) {
        Ok(bytes) => bytes.try_into().map_err(|_| anyhow::anyhow!("{} is not 32 bytes", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let mut secret = [0u8; 32];
            ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut secret)
                .map_err(|_| anyhow::anyhow!("no random numbers"))?;
            save(path, &secret)?;
            Ok(secret)
        }
        Err(e) => Err(e).with_context(|| format!("reading {}", path.display())),
    }
}

/// Writes a file only this user reads, whole or not at all.
fn save(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    let tmp = path.with_extension("tmp");
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&tmp)
        .with_context(|| format!("writing {}", tmp.display()))?;
    file.write_all(bytes)?;
    file.sync_all()?;
    std::fs::rename(&tmp, path).with_context(|| format!("writing {}", path.display()))
}

fn hex(text: &str) -> Option<Vec<u8>> {
    data_encoding::HEXLOWER_PERMISSIVE.decode(text.as_bytes()).ok()
}

fn digest(parts: &[&[u8]]) -> [u8; 32] {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    for part in parts {
        context.update(&(part.len() as u32).to_be_bytes());
        context.update(part);
    }
    context.finish().as_ref().try_into().expect("32 bytes")
}

/// The phone and the Mac a handle is for, as revocations know them: no token kept on disk.
fn pair_id(contents: &Contents) -> String {
    data_encoding::HEXLOWER.encode(&digest(&[&contents.token, &contents.host]))
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64
}

#[cfg(test)]
mod tests;
