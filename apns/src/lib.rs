//! Apple's push service (APNs), as the daemon and the push relay both reach it: a JSON Web Token
//! signed with a developer team's key (`AuthKey_<key id>.p8` from the Apple developer account),
//! and one HTTP/2 request a push.

use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, anyhow};
use serde_json::{Value, json};

/// APNs takes a token for up to an hour; a new one is made well before.
const TOKEN_LIFE: Duration = Duration::from_secs(45 * 60);
/// APNs takes a collapse id of at most this many bytes.
const MAX_COLLAPSE_BYTES: usize = 64;

/// A team's signing key, `AuthKey_<id>.p8` as Apple's developer site names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Key {
    pub id: String,
    pub path: PathBuf,
}

impl Key {
    /// The key in the folder, known by its file's name; none when there is none.
    pub fn find(dir: &Path) -> Option<Key> {
        std::fs::read_dir(dir).ok()?.flatten().find_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            let id = name.strip_prefix("AuthKey_")?.strip_suffix(".p8")?;
            (!id.is_empty()).then(|| Key { id: id.to_string(), path: entry.path() })
        })
    }
}

/// One push: the phone's app it goes to, and what it says.
pub struct Push<'a> {
    /// The device token, in hex.
    pub token: &'a str,
    /// The app's bundle id.
    pub topic: &'a str,
    /// The team whose key signs the push: the app's.
    pub team: &'a str,
    /// A build from Xcode, served by APNs' development environment.
    pub sandbox: bool,
    /// A newer push with the same id takes the place of the older on the phone.
    pub collapse: Option<&'a str>,
    pub payload: &'a Value,
}

/// Why a push didn't go.
#[derive(Debug)]
pub enum Error {
    /// The token no longer reaches an app (deleted, or never this topic's): it should be forgotten.
    Gone(String),
    /// APNs refused the push for another reason, with its status and why.
    Refused { status: u16, reason: String },
    /// APNs couldn't be reached, or the key couldn't sign.
    Failed(anyhow::Error),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Gone(reason) => write!(f, "the token is gone ({reason})"),
            Error::Refused { status, reason } => write!(f, "APNs answered {status} {reason}"),
            Error::Failed(e) => write!(f, "{e:#}"),
        }
    }
}

impl std::error::Error for Error {}

/// An HTTP client for APNs: HTTP/2 where the server speaks it, rustls on ring with the system's
/// trusted roots.
pub fn client() -> anyhow::Result<reqwest::Client> {
    client_builder().build().context("building the HTTP client")
}

/// What [`client`] builds, for a client of other settings (a policy for redirects): it is
/// reqwest's own builder once rustls has its crypto provider, which it needs before any build.
pub fn client_builder() -> reqwest::ClientBuilder {
    let _ = rustls::crypto::ring::default_provider().install_default();
    reqwest::Client::builder().timeout(Duration::from_secs(15))
}

pub struct Apns {
    client: reqwest::Client,
    /// All pushes go here instead of Apple's servers: a test's.
    server: Option<String>,
    /// The signed token, with what it was made for: the team and the key.
    bearer: Mutex<Option<Bearer>>,
}

struct Bearer {
    team: String,
    key_id: String,
    token: String,
    made: Instant,
}

impl Apns {
    pub fn new(client: reqwest::Client) -> Self {
        Self { client, server: None, bearer: Mutex::new(None) }
    }

    /// Sends every push to this server (`http://127.0.0.1:…`) instead of Apple's.
    pub fn with_server(mut self, server: impl Into<String>) -> Self {
        self.server = Some(server.into());
        self
    }

    pub async fn send(&self, key: &Key, push: &Push<'_>) -> Result<(), Error> {
        // The token goes into the URL: anything but hex is no token.
        if push.token.is_empty() || !push.token.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Error::Gone("BadDeviceToken".into()));
        }
        let bearer = self.bearer(push.team, key).map_err(Error::Failed)?;
        let server = match &self.server {
            Some(server) => server.clone(),
            None if push.sandbox => "https://api.sandbox.push.apple.com".into(),
            None => "https://api.push.apple.com".into(),
        };
        let mut request = self
            .client
            .post(format!("{server}/3/device/{}", push.token))
            .header("authorization", format!("bearer {bearer}"))
            .header("apns-topic", push.topic)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10");
        if let Some(collapse) = push.collapse {
            request = request.header("apns-collapse-id", truncate(collapse, MAX_COLLAPSE_BYTES));
        }
        let response = request
            .body(push.payload.to_string())
            .send()
            .await
            .map_err(|e| Error::Failed(anyhow!(e).context("reaching APNs")))?;
        let status = response.status();
        if status.is_success() {
            return Ok(());
        }
        let reason = reason(response).await;
        if status.as_u16() == 410
            || matches!(reason.as_str(), "BadDeviceToken" | "Unregistered" | "DeviceTokenNotForTopic")
        {
            return Err(Error::Gone(if reason.is_empty() { status.to_string() } else { reason }));
        }
        if matches!(reason.as_str(), "ExpiredProviderToken" | "InvalidProviderToken") {
            *self.bearer.lock().unwrap() = None;
        }
        Err(Error::Refused { status: status.as_u16(), reason })
    }

    /// The signed token APNs takes, made again before it ages.
    fn bearer(&self, team: &str, key: &Key) -> anyhow::Result<String> {
        let mut kept = self.bearer.lock().unwrap();
        if let Some(b) = kept.as_ref()
            && b.team == team
            && b.key_id == key.id
            && b.made.elapsed() < TOKEN_LIFE
        {
            return Ok(b.token.clone());
        }
        let pem = std::fs::read_to_string(&key.path).with_context(|| format!("reading {}", key.path.display()))?;
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
        let token = sign_token(&pem, team, &key.id, now)?;
        *kept = Some(Bearer { team: team.into(), key_id: key.id.clone(), token: token.clone(), made: Instant::now() });
        Ok(token)
    }
}

/// APNs says why it refused in `{"reason": "BadDeviceToken"}`.
async fn reason(response: reqwest::Response) -> String {
    response
        .bytes()
        .await
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v.get("reason").and_then(Value::as_str).map(str::to_string))
        .unwrap_or_default()
}

/// At most `max` bytes, cut at a character's edge.
fn truncate(text: &str, max: usize) -> &str {
    let mut end = text.len().min(max);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// A JSON Web Token for APNs, signed with the team's key: `{"alg":"ES256","kid":…}.{"iss":team,"iat":…}`.
pub fn sign_token(pem: &str, team: &str, key_id: &str, now_secs: u64) -> anyhow::Result<String> {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};
    let b64: String = pem.lines().filter(|l| !l.starts_with("-----")).map(str::trim).collect();
    let der = data_encoding::BASE64.decode(b64.as_bytes()).context("the key is not base64 PEM")?;
    let rng = ring::rand::SystemRandom::new();
    let key = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &rng)
        .map_err(|e| anyhow!("not a P-256 key: {e}"))?;
    let url = |bytes: &[u8]| data_encoding::BASE64URL_NOPAD.encode(bytes);
    let header = url(json!({ "alg": "ES256", "kid": key_id }).to_string().as_bytes());
    let claims = url(json!({ "iss": team, "iat": now_secs }).to_string().as_bytes());
    let message = format!("{header}.{claims}");
    let signature = key.sign(&rng, message.as_bytes()).map_err(|_| anyhow!("signing failed"))?;
    Ok(format!("{message}.{}", url(signature.as_ref())))
}

/// A fresh P-256 key as Apple's developer site gives one (PKCS#8 in PEM), for tests.
pub fn test_key_pem() -> String {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};
    let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &ring::rand::SystemRandom::new())
        .expect("a P-256 key");
    let body = data_encoding::BASE64.encode(pkcs8.as_ref());
    let lines: Vec<&str> = body.as_bytes().chunks(64).map(|c| std::str::from_utf8(c).unwrap()).collect();
    format!("-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n", lines.join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signs_a_token_apns_reads() {
        use ring::signature::{
            ECDSA_P256_SHA256_FIXED, ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair, UnparsedPublicKey,
        };
        let pem = test_key_pem();
        let token = sign_token(&pem, "TEAM123456", "KEY1234567", 1_800_000_000).unwrap();
        let parts: Vec<&str> = token.split('.').collect();
        assert_eq!(parts.len(), 3);
        let decode = |s: &str| data_encoding::BASE64URL_NOPAD.decode(s.as_bytes()).unwrap();
        let header: Value = serde_json::from_slice(&decode(parts[0])).unwrap();
        let claims: Value = serde_json::from_slice(&decode(parts[1])).unwrap();
        assert_eq!(header, json!({"alg": "ES256", "kid": "KEY1234567"}));
        assert_eq!(claims, json!({"iss": "TEAM123456", "iat": 1_800_000_000u64}));
        let b64: String = pem.lines().filter(|l| !l.starts_with("-----")).collect();
        let der = data_encoding::BASE64.decode(b64.as_bytes()).unwrap();
        let key =
            EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &ring::rand::SystemRandom::new()).unwrap();
        let public = UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, key.public_key().as_ref().to_vec());
        public.verify(format!("{}.{}", parts[0], parts[1]).as_bytes(), &decode(parts[2])).unwrap();
    }

    #[test]
    fn finds_the_key_by_its_name() {
        let dir = std::env::temp_dir().join(format!("aeon-apns-key-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(Key::find(&dir), None);
        std::fs::write(dir.join("AuthKey_.p8"), "").unwrap();
        std::fs::write(dir.join("notes.txt"), "").unwrap();
        assert_eq!(Key::find(&dir), None);
        std::fs::write(dir.join("AuthKey_ABC123.p8"), "").unwrap();
        assert_eq!(Key::find(&dir).map(|k| k.id), Some("ABC123".into()));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn cuts_a_collapse_id_at_a_character() {
        assert_eq!(truncate("abc", 64), "abc");
        assert_eq!(truncate(&"я".repeat(40), 64).len(), 64);
        assert_eq!(truncate(&format!("a{}", "я".repeat(40)), 64).len(), 63);
    }
}
