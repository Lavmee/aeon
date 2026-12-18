//! The daemon's home (`aeond` in the system's config folder: `~/Library/Application Support/aeond`
//! on a Mac, `~/.config/aeond` on Linux) and the files this module keeps there:
//! - `secret.key`: the endpoint's Ed25519 key. Its public half is the address phones dial and the
//!   key the push relay checks a Mac's requests against: losing it unpairs every phone.
//! - `devices.json`: paired phones, by endpoint id, with where each takes pushes.
//! - `pairing.json`: the one pending pairing token, written by `aeond pair`.
//! - `decisions.json`: where the decisions of sessions open on the Mac go, as a phone set it.
//! - `agents.json`: which harnesses (`claude`, `antigravity`, `codex`, `dsh`) are disabled on this host.
//!
//! The rest of the home belongs to the code that writes it: `daemon.lock` (one daemon per home)
//! and `name` (the name a server goes by) in `main.rs`; `status.json` for the menu bar app in
//! `status.rs`; the mod's `bridge.sock` in `desktop.rs`; `commands.json` in `commands.rs`;
//! `models.json` in `models.rs`; `claude-remotes.json` in `claude_files.rs`; `uploads/` from
//! phones in `uploads.rs`; `update.json`, `update.sh` and `update.log` in `update.rs`; and a
//! developer's own APNs key, `AuthKey_<key id>.p8`, read by `push.rs`.

use std::collections::BTreeSet;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use aeon_proto::{DecisionRoute, PushTarget};
use anyhow::{Context, Result, bail};
use iroh::{EndpointId, SecretKey};
use serde::{Deserialize, Serialize};

pub const PAIRING_TTL: Duration = Duration::from_secs(10 * 60);

#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub paired_at_ms: u64,
    /// Where its push notifications go, once its app asked for them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push: Option<PushTarget>,
    /// What it is, as its app says when it pairs: `mac` for the Mac app; none for a phone.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    /// The Mac app on this very machine, paired through the menu bar app (`aeond pair --local`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub local: bool,
}

#[derive(Serialize, Deserialize, Debug)]
struct PendingPairing {
    token: String,
    expires_at_ms: u64,
    /// Made by the menu bar app for the Mac app on this machine, not shown as a QR code.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    local: bool,
}

/// `decisions.json`.
#[derive(Serialize, Deserialize)]
struct RouteFile {
    route: DecisionRoute,
}

/// `agents.json`.
#[derive(Serialize, Deserialize, Default)]
struct AgentsFile {
    #[serde(default)]
    disabled: BTreeSet<String>,
    // Codex needs no plugin installation. Upgrading the daemon must not expose its threads.
    #[serde(default)]
    codex: bool,
}

/// `devices.json` as read, and what told that file apart then: its modification time, size and
/// inode. The time alone isn't enough on Linux, where it moves in steps of milliseconds; a write
/// replaces the file (`write_private` renames), so a new inode tells it in any case.
type DevicesRead = ((SystemTime, u64, u64), Vec<Device>);
type AgentsRead = ((SystemTime, u64, u64), BTreeSet<String>);

#[derive(Clone, Debug)]
pub struct Store {
    home: PathBuf,
    /// `devices.json` as last read, by its modification time: every phone request asks.
    devices: std::sync::Arc<std::sync::Mutex<Option<DevicesRead>>>,
    /// `agents.json` as last read, by its modification time.
    agents: std::sync::Arc<std::sync::Mutex<Option<AgentsRead>>>,
}

/// What the home was called before Aeon: `cc-remoted`, beside it.
const OLD_HOME: &str = "cc-remoted";

/// Takes the home of before over, once: its key is the endpoint id phones know this machine by,
/// and it holds the paired devices and the push key.
fn move_old_home(home: &Path) -> Result<()> {
    let Some(old) = home.parent().map(|p| p.join(OLD_HOME)) else { return Ok(()) };
    if home.exists() || !old.is_dir() || home.file_name().is_none_or(|n| n == OLD_HOME) {
        return Ok(());
    }
    std::fs::rename(&old, home).with_context(|| format!("moving {} to {}", old.display(), home.display()))
}

impl Store {
    pub fn open(home: Option<PathBuf>) -> Result<Self> {
        let home = match home {
            Some(h) => h,
            None => dirs::config_dir().context("no config dir")?.join("aeond"),
        };
        move_old_home(&home)?;
        std::fs::create_dir_all(&home)?;
        std::fs::set_permissions(&home, std::fs::Permissions::from_mode(0o700))?;
        Ok(Self { home, devices: Default::default(), agents: Default::default() })
    }

    pub fn home(&self) -> &Path {
        &self.home
    }

    pub fn secret_key(&self) -> Result<SecretKey> {
        let path = self.home.join("secret.key");
        if let Ok(hex) = std::fs::read_to_string(&path) {
            let bytes = data_encoding::HEXLOWER.decode(hex.trim().as_bytes()).context("corrupt secret.key")?;
            let bytes: [u8; 32] = bytes.try_into().ok().context("secret.key must be 32 bytes")?;
            return Ok(SecretKey::from_bytes(&bytes));
        }
        let key = SecretKey::generate();
        write_private(&path, data_encoding::HEXLOWER.encode(&key.to_bytes()).as_bytes())?;
        Ok(key)
    }

    /// Paired phones; read again only when the file changed (`aeond revoke` writes it too).
    pub fn devices(&self) -> Result<Vec<Device>> {
        let path = self.home.join("devices.json");
        let modified = match std::fs::metadata(&path) {
            Ok(meta) => (meta.modified()?, meta.len(), std::os::unix::fs::MetadataExt::ino(&meta)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e.into()),
        };
        if let Some((at, devices)) = &*self.devices.lock().unwrap()
            && *at == modified
        {
            return Ok(devices.clone());
        }
        let devices: Vec<Device> = serde_json::from_slice(&std::fs::read(&path)?).context("corrupt devices.json")?;
        *self.devices.lock().unwrap() = Some((modified, devices.clone()));
        Ok(devices)
    }

    pub fn is_paired(&self, id: &EndpointId) -> Result<bool> {
        let id = id.to_string();
        Ok(self.devices()?.iter().any(|d| d.id == id))
    }

    fn save_devices(&self, devices: &[Device]) -> Result<()> {
        write_private(&self.home.join("devices.json"), &serde_json::to_vec_pretty(devices)?)
    }

    /// Removes devices whose id or name starts with `prefix`. Returns how many.
    pub fn revoke(&self, prefix: &str) -> Result<usize> {
        let mut devices = self.devices()?;
        let before = devices.len();
        devices.retain(|d| !(d.id.starts_with(prefix) || d.name == prefix));
        self.save_devices(&devices)?;
        Ok(before - devices.len())
    }

    /// Creates a fresh one-time token, replacing any earlier one; `local` for the Mac app on this
    /// machine, which the menu bar app hands it to.
    pub fn begin_pairing(&self, local: bool) -> Result<String> {
        let mut bytes = [0u8; 16];
        getrandom::fill(&mut bytes).map_err(|e| anyhow::anyhow!("rng: {e}"))?;
        let token = data_encoding::BASE32_NOPAD.encode(&bytes).to_lowercase();
        let expires_at_ms = now_ms() + PAIRING_TTL.as_millis() as u64;
        let pending = PendingPairing { token: token.clone(), expires_at_ms, local };
        write_private(&self.home.join("pairing.json"), &serde_json::to_vec(&pending)?)?;
        Ok(token)
    }

    pub fn pairing_open(&self) -> bool {
        self.pending().is_some()
    }

    fn pending(&self) -> Option<PendingPairing> {
        let bytes = std::fs::read(self.home.join("pairing.json")).ok()?;
        let p: PendingPairing = serde_json::from_slice(&bytes).ok()?;
        (p.expires_at_ms > now_ms()).then_some(p)
    }

    /// Consumes the pending token if `token` matches and adds the device, of the `kind` its app
    /// says; it is this machine's own when the token was made for it.
    pub fn complete_pairing(&self, token: &str, id: &EndpointId, name: &str, kind: Option<&str>) -> Result<()> {
        let Some(pending) = self.pending() else { bail!("no pairing in progress (run `aeond pair`)") };
        if !constant_time_eq(pending.token.as_bytes(), token.as_bytes()) {
            bail!("wrong pairing token");
        }
        std::fs::remove_file(self.home.join("pairing.json"))?;
        let mut devices = self.devices()?;
        let id = id.to_string();
        devices.retain(|d| d.id != id);
        let name: String = name.chars().filter(|c| !c.is_control()).take(64).collect();
        let kind = kind.filter(|k| (1..=16).contains(&k.len()) && k.bytes().all(|b| b.is_ascii_lowercase()));
        devices.push(Device {
            id,
            name,
            paired_at_ms: now_ms(),
            push: None,
            kind: kind.map(str::to_string),
            local: pending.local,
        });
        self.save_devices(&devices)
    }

    /// Where the device's push notifications go now; none stops them.
    pub fn set_push(&self, id: &EndpointId, target: Option<PushTarget>) -> Result<()> {
        let mut devices = self.devices()?;
        let id = id.to_string();
        let Some(device) = devices.iter_mut().find(|d| d.id == id) else { bail!("this device is not paired") };
        if device.push == target {
            return Ok(());
        }
        device.push = target;
        self.save_devices(&devices)
    }

    /// Where the decisions of sessions open on the Mac go, as a phone last set it.
    pub fn decision_route(&self) -> DecisionRoute {
        let Ok(bytes) = std::fs::read(self.home.join("decisions.json")) else { return DecisionRoute::default() };
        serde_json::from_slice::<RouteFile>(&bytes).map(|file| file.route).unwrap_or_default()
    }

    pub fn set_decision_route(&self, route: DecisionRoute) -> Result<()> {
        write_private(&self.home.join("decisions.json"), &serde_json::to_vec_pretty(&RouteFile { route })?)
    }

    /// Codex stays disabled until explicitly enabled, including with an older agents file.
    pub fn disabled_agents(&self) -> BTreeSet<String> {
        let path = self.home.join("agents.json");
        let defaults = || BTreeSet::from([crate::agents::codex::ID.to_string()]);
        let Ok(meta) = std::fs::metadata(&path) else {
            *self.agents.lock().unwrap() = None;
            return defaults();
        };
        let Ok(mtime) = meta.modified() else {
            return defaults();
        };
        let key = (mtime, meta.len(), std::os::unix::fs::MetadataExt::ino(&meta));
        if let Some((at, disabled)) = &*self.agents.lock().unwrap()
            && *at == key
        {
            return disabled.clone();
        }
        let disabled = std::fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<AgentsFile>(&bytes).ok())
            .map(|mut file| {
                if !file.codex {
                    file.disabled.insert(crate::agents::codex::ID.into());
                }
                file.disabled
            })
            .unwrap_or_else(defaults);
        *self.agents.lock().unwrap() = Some((key, disabled.clone()));
        disabled
    }

    /// Enables or disables a harness (`claude`, `antigravity`, `codex`, `dsh`) in `agents.json`.
    pub fn set_agent_enabled(&self, id: &str, enabled: bool) -> Result<()> {
        let mut disabled = self.disabled_agents();
        if enabled {
            disabled.remove(id);
        } else {
            disabled.insert(id.to_string());
        }
        write_private(
            &self.home.join("agents.json"),
            &serde_json::to_vec_pretty(&AgentsFile { codex: !disabled.contains(crate::agents::codex::ID), disabled })?,
        )?;
        *self.agents.lock().unwrap() = None;
        Ok(())
    }

    /// The paired devices that take push notifications.
    pub fn push_targets(&self) -> Vec<(String, PushTarget)> {
        self.devices().unwrap_or_default().into_iter().filter_map(|d| Some((d.id, d.push?))).collect()
    }

    /// Stops pushes to the device's address that no longer takes them, unless it has given a new
    /// one meanwhile.
    pub fn forget_push(&self, id: &str, target: &PushTarget) -> Result<()> {
        let mut devices = self.devices()?;
        let Some(device) = devices.iter_mut().find(|d| d.id == id && d.push.as_ref() == Some(target)) else {
            return Ok(());
        };
        device.push = None;
        self.save_devices(&devices)
    }
}

/// Writes a file only this user reads, whole or not at all, and on the disk before it returns.
pub fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    write_atomic(path, bytes, true)
}

/// As `write_private`, for a snapshot written again in a moment anyway (`status.json`): without
/// forcing it onto the disk, which on a Mac flushes the whole drive's cache.
pub fn write_snapshot(path: &Path, bytes: &[u8]) -> Result<()> {
    write_atomic(path, bytes, false)
}

fn write_atomic(path: &Path, bytes: &[u8], durable: bool) -> Result<()> {
    let tmp = path.with_extension("tmp");
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .open(&tmp)
            .with_context(|| format!("writing {}", tmp.display()))?;
        f.write_all(bytes)?;
        if durable {
            f.sync_all()?;
        }
    }
    std::fs::rename(&tmp, path)?;
    Ok(())
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_home_of_before_is_taken_over_with_its_key() {
        let parent = std::env::temp_dir().join(format!("aeon-home-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&parent);
        let old = Store::open(Some(parent.join(OLD_HOME))).unwrap();
        let id = old.secret_key().unwrap().public();
        let store = Store::open(Some(parent.join("aeond"))).unwrap();
        assert_eq!(store.secret_key().unwrap().public(), id, "the same endpoint id: phones stay paired");
        assert!(!parent.join(OLD_HOME).exists());
        // Once moved, a new folder of the old name is left alone.
        std::fs::create_dir_all(parent.join(OLD_HOME)).unwrap();
        Store::open(Some(parent.join("aeond"))).unwrap();
        assert!(parent.join(OLD_HOME).exists());
        let _ = std::fs::remove_dir_all(&parent);
    }

    #[test]
    fn pairing_is_one_time_and_checks_token() {
        let dir = std::env::temp_dir().join(format!("ccr-store-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = Store::open(Some(dir.clone())).unwrap();
        let phone = SecretKey::generate().public();

        assert!(store.complete_pairing("x", &phone, "iPhone", None).is_err(), "nothing pending");
        let token = store.begin_pairing(false).unwrap();
        assert!(store.complete_pairing("wrong", &phone, "iPhone", None).is_err());
        store.complete_pairing(&token, &phone, "iPhone", None).unwrap();
        assert!(store.is_paired(&phone).unwrap());
        assert!(store.complete_pairing(&token, &phone, "iPhone", None).is_err(), "token is single-use");
        assert!(!store.devices().unwrap()[0].local, "a phone's QR code is no local pairing");

        // The Mac app here, through the menu bar app: local, whatever it says of itself.
        let mac = SecretKey::generate().public();
        store.complete_pairing(&store.begin_pairing(true).unwrap(), &mac, "MacBook Pro", Some("mac")).unwrap();
        let device = store.devices().unwrap().into_iter().find(|d| d.id == mac.to_string()).unwrap();
        assert!(device.local);
        assert_eq!(device.kind.as_deref(), Some("mac"));
        let other = SecretKey::generate().public();
        store.complete_pairing(&store.begin_pairing(false).unwrap(), &other, "Mac", Some("Mac; drop")).unwrap();
        let device = store.devices().unwrap().into_iter().find(|d| d.id == other.to_string()).unwrap();
        assert_eq!(device.kind, None, "a kind is a short word");

        // The key survives a reload.
        assert_eq!(store.secret_key().unwrap().public(), store.secret_key().unwrap().public());
        assert_eq!(store.revoke("iPhone").unwrap(), 1);
        assert!(!store.is_paired(&phone).unwrap());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn forgets_a_gone_push_address_but_not_a_newer_one() {
        let dir = std::env::temp_dir().join(format!("aeon-store-push-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = Store::open(Some(dir.clone())).unwrap();
        let phone = SecretKey::generate().public();
        store.complete_pairing(&store.begin_pairing(false).unwrap(), &phone, "iPhone", None).unwrap();
        let target = |token: &str| PushTarget {
            token: token.into(),
            topic: "tech.app".into(),
            team: "TEAM".into(),
            sandbox: false,
            finished: None,
            relay: None,
            language: None,
        };
        store.set_push(&phone, Some(target("new"))).unwrap();
        // A push to the old address failed after the phone gave a new one.
        store.forget_push(&phone.to_string(), &target("old")).unwrap();
        assert_eq!(store.push_targets().len(), 1);
        store.forget_push(&phone.to_string(), &target("new")).unwrap();
        assert!(store.push_targets().is_empty());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn agents_json_persists_disabled_harnesses() {
        let dir = std::env::temp_dir().join(format!("aeon-store-agents-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = Store::open(Some(dir.clone())).unwrap();
        assert_eq!(store.disabled_agents(), BTreeSet::from(["codex".into()]));
        std::fs::write(dir.join("agents.json"), r#"{"disabled":[]}"#).unwrap();
        assert!(store.disabled_agents().contains("codex"));
        store.set_agent_enabled("codex", true).unwrap();
        store.set_agent_enabled("claude", false).unwrap();
        store.set_agent_enabled("dsh", false).unwrap();
        assert_eq!(store.disabled_agents(), BTreeSet::from(["claude".into(), "dsh".into()]));

        // A fresh Store sees the saved file.
        let reloaded = Store::open(Some(dir.clone())).unwrap();
        assert_eq!(reloaded.disabled_agents(), BTreeSet::from(["claude".into(), "dsh".into()]));

        reloaded.set_agent_enabled("claude", true).unwrap();
        assert_eq!(reloaded.disabled_agents(), BTreeSet::from(["dsh".into()]));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
