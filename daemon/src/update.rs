//! The daemon updating itself from the project's releases on GitHub. It finds a newer release,
//! downloads that release's `install.sh`, checks it against the release's `SHA256SUMS` and starts it
//! apart from itself. The script is the one a person runs to install or update (`curl … | sh`): it
//! downloads and checks the release's files, waits until the daemon runs no Claude for a phone,
//! replaces the daemon (the menu bar app on a Mac, the binaries and the service on Linux) and starts
//! it again.
//!
//! In the daemon's home: `update.json` (how it updates, the newest release seen, an install under
//! way), the script it downloaded (`update.sh`) and the script's output (`update.log`).

use std::io::Write;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use aeon_proto::{UpdateMode, UpdateState};
use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};

use crate::server::Daemon;
use crate::store::{now_ms, write_private};

/// Where the releases are. `AEON_REPO_URL` takes its place for a test against a server of one's
/// own, and the script then takes the release's files from there too.
const REPO_URL: &str = "https://github.com/Lavmee/aeon";
const USER_AGENT: &str = concat!("aeond/", env!("CARGO_PKG_VERSION"));
/// The first check waits a while after the start: a daemon restarted over and over shouldn't ask
/// each time, and the network may not be up yet.
const FIRST_CHECK: u64 = 5 * 60 * 1000;
const CHECK_EVERY: u64 = 6 * 60 * 60 * 1000;
/// After a check that failed.
const RETRY: u64 = 60 * 60 * 1000;
/// An install not seen through by then failed: the script stopped on an error, or still waits for
/// a run of Claude.
const GIVE_UP: u64 = 60 * 60 * 1000;
/// A release that failed to install isn't tried by itself again before then. `aeond update` tries
/// it at once.
const AFTER_FAILURE: u64 = 24 * 60 * 60 * 1000;
/// How often the daemon reads `update.json` (`aeond update` writes it) and looks whether it is free.
const TICK: Duration = Duration::from_secs(10);
const SETTINGS: &str = "update.json";
const SCRIPT: &str = "update.sh";
/// The script's output, and why a download failed.
const LOG: &str = "update.log";
/// The line `update.sh` starts with, before the release's script, to head its output in the log.
/// It is in the file rather than on the command line, where systemd-run would expand the `$`s
/// itself.
const HEADER: &str = "echo \"=== $(date) aeond $AEON_FROM → $AEON_TO\"\n";
/// Where `install.sh` puts the menu bar app on a Mac, with the daemon inside.
const MAC_APP: &str = "/Applications/Aeon.app";

/// A version of aeond, `major.minor.patch` as `daemon/Cargo.toml` has it, and a release's tag
/// (`vX.Y.Z`). A prerelease (`0.2.0-rc.1`) comes before its release.
#[derive(Clone, PartialEq, Eq, Debug, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
struct Version {
    numbers: [u64; 3],
    pre: Option<String>,
}

impl Version {
    fn current() -> Self {
        Self::parse(env!("CARGO_PKG_VERSION")).expect("the crate's version is major.minor.patch")
    }

    fn parse(text: &str) -> Option<Self> {
        let text = text.strip_prefix('v').unwrap_or(text);
        let (core, pre) = match text.split_once('-') {
            Some((core, pre)) if !pre.is_empty() => (core, Some(pre.to_string())),
            Some(_) => return None,
            None => (text, None),
        };
        let mut parts = core.split('.').map(|p| p.parse::<u64>().ok());
        let numbers = [parts.next()??, parts.next()??, parts.next()??];
        parts.next().is_none().then_some(Self { numbers, pre })
    }

    fn tag(&self) -> String {
        format!("v{self}")
    }
}

impl Ord for Version {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        use std::cmp::Ordering;
        self.numbers.cmp(&other.numbers).then_with(|| match (&self.pre, &other.pre) {
            (None, None) => Ordering::Equal,
            (None, Some(_)) => Ordering::Greater,
            (Some(_), None) => Ordering::Less,
            (Some(a), Some(b)) => a.cmp(b),
        })
    }
}

impl PartialOrd for Version {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl std::fmt::Display for Version {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let [major, minor, patch] = self.numbers;
        write!(f, "{major}.{minor}.{patch}")?;
        if let Some(pre) = &self.pre {
            write!(f, "-{pre}")?;
        }
        Ok(())
    }
}

impl TryFrom<String> for Version {
    type Error = String;

    fn try_from(text: String) -> Result<Self, String> {
        Self::parse(&text).ok_or_else(|| format!("not a version: {text}"))
    }
}

impl From<Version> for String {
    fn from(version: Version) -> Self {
        version.to_string()
    }
}

/// How the daemon updates itself, set with `aeond update --mode`.
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    /// Check every six hours, and install a newer release once the daemon is free.
    #[default]
    Auto,
    /// Check every six hours; install only on `aeond update`.
    Check,
    /// Don't ask GitHub: `aeond update` checks and installs.
    Off,
}

impl From<Mode> for UpdateMode {
    fn from(mode: Mode) -> Self {
        match mode {
            Mode::Auto => Self::Auto,
            Mode::Check => Self::Check,
            Mode::Off => Self::Off,
        }
    }
}

impl From<UpdateMode> for Mode {
    fn from(mode: UpdateMode) -> Self {
        match mode {
            UpdateMode::Auto => Self::Auto,
            UpdateMode::Check => Self::Check,
            UpdateMode::Off => Self::Off,
        }
    }
}

/// `update.json`.
#[derive(Serialize, Deserialize, Default, Debug, PartialEq)]
struct Settings {
    #[serde(default)]
    mode: Mode,
    /// The newest release at the last check, and when that was.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    latest: Option<Version>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    checked_at_ms: Option<u64>,
    /// `aeond update` asked for the newer release once the daemon is free, whatever the mode.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    now: bool,
    /// The script started and not seen through yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pending: Option<Pending>,
    /// The last release that failed to install.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    failed: Option<Failed>,
}

#[derive(Serialize, Deserialize, Debug, PartialEq)]
struct Pending {
    from: Version,
    to: Version,
    at_ms: u64,
}

#[derive(Serialize, Deserialize, Debug, PartialEq)]
struct Failed {
    version: Version,
    /// Not tried by itself again before then.
    until_ms: u64,
}

/// What became of the install started last.
#[derive(Debug, PartialEq)]
enum Settled {
    Installed { from: Version },
    Failed { to: Version },
}

impl Settings {
    /// The file as it is, or the defaults when there is none or it can't be read.
    fn load(home: &Path) -> Self {
        std::fs::read(home.join(SETTINGS)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
    }

    fn save(&self, home: &Path) -> Result<()> {
        write_private(&home.join(SETTINGS), &serde_json::to_vec_pretty(self)?)
    }

    /// Ends the install under way once its outcome is known: this daemon is the new version, or it
    /// has been too long.
    fn settle(&mut self, current: &Version, now: u64) -> Option<Settled> {
        let pending = self.pending.as_ref()?;
        if pending.to <= *current {
            let pending = self.pending.take()?;
            self.failed = None;
            return Some(Settled::Installed { from: pending.from });
        }
        if now.saturating_sub(pending.at_ms) < GIVE_UP {
            return None;
        }
        let pending = self.pending.take()?;
        self.failed = Some(Failed { version: pending.to.clone(), until_ms: now + AFTER_FAILURE });
        Some(Settled::Failed { to: pending.to })
    }

    /// Whether the daemon asks GitHub now.
    fn due(&self, now: u64) -> bool {
        self.mode != Mode::Off && self.checked_at_ms.is_none_or(|at| now >= at.saturating_add(CHECK_EVERY))
    }

    /// The release to install as soon as the daemon is free, if any.
    fn wanted(&self, current: &Version, now: u64) -> Option<&Version> {
        let latest = self.latest.as_ref().filter(|v| *v > current)?;
        if self.pending.is_some() {
            return None;
        }
        if self.now {
            return Some(latest);
        }
        let held_back = self.failed.as_ref().is_some_and(|f| f.version == *latest && now < f.until_ms);
        (self.mode == Mode::Auto && !held_back).then_some(latest)
    }

    /// What a device sees of updates; `cannot` is why this daemon can't replace itself, if so.
    fn state(&self, current: &Version, now: u64, cannot: Option<String>) -> UpdateState {
        let newer = |v: &&Version| *v > current;
        UpdateState {
            current: current.to_string(),
            mode: self.mode.into(),
            latest: self.latest.as_ref().filter(newer).map(Version::to_string),
            checked_at_ms: self.checked_at_ms,
            queued: cannot.is_none() && self.wanted(current, now).is_some(),
            installing: self.pending.as_ref().map(|p| p.to.to_string()),
            failed: self.failed.as_ref().map(|f| &f.version).filter(newer).map(Version::to_string),
            cannot,
        }
    }
}

/// What `status.json` says of updates, for the menu bar app.
#[derive(Serialize)]
pub struct Report {
    mode: Mode,
    /// A release newer than this daemon.
    #[serde(skip_serializing_if = "Option::is_none")]
    latest: Option<Version>,
    /// The release being installed.
    #[serde(skip_serializing_if = "Option::is_none")]
    installing: Option<Version>,
    /// A newer release that failed to install: `update.log` says why.
    #[serde(skip_serializing_if = "Option::is_none")]
    failed: Option<Version>,
}

pub fn report(home: &Path) -> Report {
    let settings = Settings::load(home);
    let current = Version::current();
    let newer = |v: &Version| *v > current;
    Report {
        mode: settings.mode,
        latest: settings.latest.filter(newer),
        installing: settings.pending.map(|p| p.to),
        failed: settings.failed.map(|f| f.version).filter(newer),
    }
}

/// How this daemon was installed, when by `install.sh`: only then can the script replace it.
#[derive(Clone, Copy, Debug)]
enum Target {
    Mac,
    /// The system's service, as root.
    LinuxSystem,
    /// A user's own service.
    LinuxUser,
}

/// Where `install.sh` puts aeond, if this one runs from there and the script can install `version`
/// (`None`: any release) there; otherwise why not.
fn target(version: Option<&Version>) -> Result<Target, String> {
    let exe = std::env::current_exe()
        .and_then(|e| e.canonicalize())
        .map_err(|e| format!("can't tell where it runs from: {e}"))?;
    if cfg!(target_os = "macos") {
        let app = Path::new(MAC_APP);
        if exe != app.join("Contents/MacOS/aeond") {
            return Err(format!("it runs from {}, not from {MAC_APP}", exe.display()));
        }
        // The script swaps the whole app; without a password to give `sudo`, that takes an app
        // this user may take out of a folder they may change. The Mac's other users run the same
        // app, which the one who installed it updates: once it is the release wanted, the script
        // only restarts this user's Aeon in it.
        if replaceable(app) || version.is_some_and(|v| app_version(app).as_ref() == Some(v)) {
            return Ok(Target::Mac);
        }
        return Err(if may_write(Path::new("/Applications")) {
            "Aeon.app in /Applications belongs to another user of this Mac: a new version comes once they install it"
                .into()
        } else {
            "only an administrator may change /Applications".into()
        });
    }
    if !cfg!(target_os = "linux") {
        return Err(format!("there are no builds for {}", std::env::consts::OS));
    }
    let root = std::fs::metadata("/proc/self").is_ok_and(|m| m.uid() == 0);
    let bin = if root {
        PathBuf::from("/usr/local/bin")
    } else {
        dirs::home_dir().ok_or("there is no home folder")?.join(".local/bin")
    };
    let installed = bin.join("aeond");
    if exe != installed.canonicalize().unwrap_or(installed) {
        return Err(format!("it runs from {}, not from {}", exe.display(), bin.display()));
    }
    if which("systemd-run").is_none() {
        return Err("there is no systemd-run here".into());
    }
    Ok(if root { Target::LinuxSystem } else { Target::LinuxUser })
}

/// Whether this user may take the app out of its folder for another: change the folder, and every
/// folder in the app to remove what it holds, as `install.sh` checks too.
fn replaceable(app: &Path) -> bool {
    fn folders_writable(dir: &Path) -> bool {
        may_write(dir)
            && std::fs::read_dir(dir).is_ok_and(|mut entries| {
                entries.all(|entry| {
                    entry.is_ok_and(|e| !e.file_type().is_ok_and(|t| t.is_dir()) || folders_writable(&e.path()))
                })
            })
    }
    app.parent().is_some_and(may_write) && folders_writable(app)
}

/// Whether this user may change what the folder holds. The system answers, as the mode alone
/// doesn't say: an access list, a read-only volume.
fn may_write(dir: &Path) -> bool {
    rustix::fs::access(dir, rustix::fs::Access::WRITE_OK).is_ok()
}

/// The version an app says it is: `CFBundleShortVersionString` in its Info.plist, which
/// `build-app.sh` leaves as XML.
fn app_version(app: &Path) -> Option<Version> {
    let plist = std::fs::read_to_string(app.join("Contents/Info.plist")).ok()?;
    let (_, rest) = plist.split_once("<key>CFBundleShortVersionString</key>")?;
    let (value, _) = rest.trim_start().strip_prefix("<string>")?.split_once("</string>")?;
    Version::parse(value.trim())
}

fn which(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path).map(|dir| dir.join(name)).find(|p| p.is_file())
}

/// Whether the aeon mod is installed in Claude Code here. On Linux the script installs it again,
/// from its release, only when asked to (`--with-mod`).
fn has_mod() -> bool {
    let config = std::env::var_os("CLAUDE_CONFIG_DIR")
        .map(PathBuf::from)
        .or_else(|| dirs::home_dir().map(|h| h.join(".claude")));
    let Some(Ok(bytes)) = config.map(|c| std::fs::read(c.join("plugins/installed_plugins.json"))) else {
        return false;
    };
    serde_json::from_slice::<serde_json::Value>(&bytes)
        .ok()
        .is_some_and(|v| v.get("plugins").and_then(|p| p.get("aeon@aeon")).is_some())
}

/// Where the releases are, and whether that is GitHub's address or a test's.
fn repo() -> (String, bool) {
    match std::env::var("AEON_REPO_URL") {
        Ok(url) if !url.is_empty() => (url.trim_end_matches('/').to_string(), true),
        _ => (REPO_URL.to_string(), false),
    }
}

fn files_url(repo: &str, version: &Version) -> String {
    format!("{repo}/releases/download/{}", version.tag())
}

/// The newest release, from where GitHub sends `releases/latest`: `…/releases/tag/vX.Y.Z`. This
/// needs no API, which has limits of its own.
async fn latest(repo: &str) -> Result<Version> {
    let client = aeon_apns::client_builder().redirect(reqwest::redirect::Policy::none()).build()?;
    let url = format!("{repo}/releases/latest");
    let res = client
        .get(&url)
        .header(reqwest::header::USER_AGENT, USER_AGENT)
        .send()
        .await
        .with_context(|| format!("asking {url}"))?;
    let location = res.headers().get(reqwest::header::LOCATION).and_then(|l| l.to_str().ok());
    match location.and_then(tag_in) {
        Some(version) if res.status().is_redirection() => Ok(version),
        _ => bail!("{url} answered {} without a release", res.status()),
    }
}

/// The release a `…/releases/tag/<tag>` address names.
fn tag_in(location: &str) -> Option<Version> {
    let (_, tag) = location.rsplit_once("/releases/tag/")?;
    Version::parse(tag.split(['?', '#']).next()?)
}

/// The checksum `SHA256SUMS` gives the file: its lines are `<hex>  <name>`, or `<hex> *<name>`.
fn checksum_of<'a>(sums: &'a str, file: &str) -> Option<&'a str> {
    sums.lines().find_map(|line| {
        let (hash, name) = line.split_once(char::is_whitespace)?;
        let name = name.trim_start();
        (name.strip_prefix('*').unwrap_or(name) == file).then_some(hash)
    })
}

/// Downloads the release's `install.sh` into the home as `update.sh`, checked against the release's
/// `SHA256SUMS` as the script checks the files it downloads itself.
async fn fetch_script(home: &Path, repo: &str, version: &Version) -> Result<PathBuf> {
    // GitHub sends a download on to its storage; like the script, follow only to https.
    let policy = reqwest::redirect::Policy::custom(|attempt| {
        if attempt.url().scheme() != "https" {
            attempt.error("a redirect away from https")
        } else if attempt.previous().len() >= 5 {
            attempt.stop()
        } else {
            attempt.follow()
        }
    });
    let client = aeon_apns::client_builder().redirect(policy).build()?;
    let base = files_url(repo, version);
    let sums = download(&client, &format!("{base}/SHA256SUMS")).await?;
    let script = download(&client, &format!("{base}/install.sh")).await?;
    let sums = String::from_utf8(sums).context("the release's SHA256SUMS isn't text")?;
    let want = checksum_of(&sums, "install.sh").context("install.sh isn't in the release's SHA256SUMS")?;
    let got = data_encoding::HEXLOWER.encode(ring::digest::digest(&ring::digest::SHA256, &script).as_ref());
    if !want.eq_ignore_ascii_case(&got) {
        bail!("the release's install.sh doesn't match its SHA256SUMS");
    }
    let path = home.join(SCRIPT);
    write_private(&path, &[HEADER.as_bytes(), &script].concat())?;
    Ok(path)
}

async fn download(client: &reqwest::Client, url: &str) -> Result<Vec<u8>> {
    let res = client
        .get(url)
        .header(reqwest::header::USER_AGENT, USER_AGENT)
        .send()
        .await
        .and_then(|r| r.error_for_status())
        .with_context(|| format!("downloading {url}"))?;
    Ok(res.bytes().await.with_context(|| format!("downloading {url}"))?.to_vec())
}

/// Downloads the release's script and starts it; `pending` in `update.json` says so until the new
/// daemon runs. A failure is noted in `update.log` too, where the menu bar app sends one to look.
async fn install(home: &Path, version: &Version, target: Target) -> Result<()> {
    let (repo, test) = repo();
    let started = async {
        let script = fetch_script(home, &repo, version).await?;
        let mut settings = Settings::load(home);
        settings.pending = Some(Pending { from: Version::current(), to: version.clone(), at_ms: now_ms() });
        settings.now = false;
        settings.save(home)?;
        let launched = launch(home, &script, target, version, test.then(|| files_url(&repo, version)));
        if launched.is_err() {
            let mut settings = Settings::load(home);
            settings.pending = None;
            settings.save(home)?;
        }
        launched
    };
    let result: Result<()> = started.await;
    if let Err(e) = &result {
        let mut settings = Settings::load(home);
        settings.now = false;
        settings.failed = Some(Failed { version: version.clone(), until_ms: now_ms() + RETRY });
        settings.save(home)?;
        if let Ok(mut log) = open_log(home) {
            let _ = writeln!(log, "=== aeond {} → {version} didn't start: {e:#}", Version::current());
        }
    }
    result
}

fn open_log(home: &Path) -> std::io::Result<std::fs::File> {
    std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(home.join(LOG))
}

/// Starts the script apart from the daemon, its output appended to `update.log`: the script stops
/// the daemon and must outlive it. On a Mac the daemon goes with the menu bar app the script
/// quits, so the script only needs a process group of its own. On Linux a restart of the service
/// ends every process of its control group, so the script runs in a unit of its own.
/// `base_url` is where a test's script takes the release's files from (`AEON_BASE_URL`).
fn launch(home: &Path, script: &Path, target: Target, version: &Version, base_url: Option<String>) -> Result<()> {
    let log = open_log(home)?;
    let mut env = vec![("AEON_FROM", Version::current().to_string()), ("AEON_TO", version.to_string())];
    // The script writes the PATH it runs with into the service, which starts Claude with it.
    for key in ["PATH", "HOME", "XDG_CONFIG_HOME"] {
        if let Ok(value) = std::env::var(key) {
            env.push((key, value));
        }
    }
    if let Some(base_url) = base_url {
        env.push(("AEON_BASE_URL", base_url));
    }
    let mut args = vec![script.as_os_str().to_owned()];
    match target {
        Target::Mac => {
            Command::new("/bin/sh")
                .args(&args)
                .envs(env)
                .stdin(Stdio::null())
                .stdout(log.try_clone()?)
                .stderr(log)
                .process_group(0)
                .spawn()
                .context("starting install.sh")?;
        }
        Target::LinuxSystem | Target::LinuxUser => {
            if has_mod() {
                args.push("--with-mod".into());
            }
            let log = home.join(LOG);
            let mut run = Command::new("systemd-run");
            if matches!(target, Target::LinuxUser) {
                run.arg("--user");
            }
            run.arg(format!("--unit=aeond-update-{}", now_ms() / 1000))
                .args(["--collect", "--quiet"])
                .arg(format!("--property=StandardOutput=append:{}", log.display()))
                .arg(format!("--property=StandardError=append:{}", log.display()));
            for (key, value) in env {
                run.arg(format!("--setenv={key}={value}"));
            }
            let out = run.arg("/bin/sh").args(&args).stdin(Stdio::null()).output()?;
            if !out.status.success() {
                bail!("systemd-run: {}", String::from_utf8_lossy(&out.stderr).trim());
            }
        }
    }
    Ok(())
}

/// Whether a restart now cuts nothing off: no run of Claude for a phone, no turn in a session open
/// on the Mac, and no decision or message waiting here, as those are kept only in memory.
fn idle(daemon: &Daemon) -> bool {
    daemon.running.lock().unwrap().is_empty()
        && !daemon.desktop.presences().values().any(|p| p.busy)
        && daemon.desktop.waiting().is_empty()
        && daemon.held.is_empty()
}

/// Whether a daemon runs on this home: its `status.json` is fresh.
fn daemon_runs(home: &Path) -> bool {
    let Ok(bytes) = std::fs::read(home.join("status.json")) else { return false };
    serde_json::from_slice::<serde_json::Value>(&bytes)
        .ok()
        .and_then(|v| v.get("updated_at_ms")?.as_u64())
        .is_some_and(|at| now_ms().saturating_sub(at) < 10_000)
}

/// Checks for a newer release as the mode says, and installs it once the daemon is free.
pub async fn run(daemon: Arc<Daemon>) {
    let home = daemon.store.home().to_path_buf();
    let current = Version::current();
    let first_check = now_ms() + FIRST_CHECK;
    let mut retry_at = 0;
    // Why this daemon can't install a release, said once for each release and reason. It is asked
    // again on every tick, as another user of the Mac may install the release in the meantime.
    let mut cannot: Option<(Version, String)> = None;
    let mut tick = tokio::time::interval(TICK);
    loop {
        tick.tick().await;
        let now = now_ms();
        let mut settings = Settings::load(&home);
        let mut changed = match settings.settle(&current, now) {
            Some(Settled::Installed { from }) => {
                tracing::info!("updated from {from} to {current}");
                true
            }
            Some(Settled::Failed { to }) => {
                tracing::warn!("the update to {to} didn't go through: see {}", home.join(LOG).display());
                true
            }
            None => false,
        };
        if settings.due(now) && now >= first_check && now >= retry_at {
            match latest(&repo().0).await {
                Ok(version) => {
                    if version > current && settings.latest.as_ref() != Some(&version) {
                        tracing::info!("aeond {version} is out");
                    }
                    settings.latest = Some(version);
                    settings.checked_at_ms = Some(now);
                    changed = true;
                }
                Err(e) => {
                    tracing::warn!("checking for an update: {e:#}");
                    retry_at = now + RETRY;
                }
            }
        }
        if changed && let Err(e) = settings.save(&home) {
            tracing::warn!("writing {SETTINGS}: {e:#}");
        }
        let Some(version) = settings.wanted(&current, now).cloned() else { continue };
        if !idle(&daemon) {
            continue;
        }
        match target(Some(&version)) {
            Ok(target) => match install(&home, &version, target).await {
                Ok(()) => tracing::info!("installing aeond {version}: see {}", home.join(LOG).display()),
                Err(e) => tracing::warn!("installing aeond {version}: {e:#}"),
            },
            Err(why) => {
                if cannot.as_ref().is_none_or(|(v, w)| *v != version || *w != why) {
                    tracing::info!("aeond {version} is out, but this one can't update itself: {why}");
                }
                cannot = Some((version, why));
                if settings.now {
                    settings.now = false;
                    let _ = settings.save(&home);
                }
            }
        }
    }
}

/// `Request::Update`: what `aeond update` does, asked by a paired device, and where updates stand
/// after it. The device can't name a release or where it comes from: only the newest one of the
/// project's, as the daemon finds it itself.
pub async fn request(home: &Path, mode: Option<UpdateMode>, check: bool, install: bool) -> Result<UpdateState> {
    if let Some(mode) = mode {
        let mut settings = Settings::load(home);
        if settings.mode != mode.into() {
            settings.mode = mode.into();
            settings.save(home)?;
            tracing::info!("a device set updates to {mode:?}");
        }
    }
    let current = Version::current();
    if check || install {
        let latest = latest(&repo().0).await.context("GitHub couldn't be asked for the newest release")?;
        let mut settings = Settings::load(home);
        settings.latest = Some(latest.clone());
        settings.checked_at_ms = Some(now_ms());
        // As `aeond update` with a daemon running: the daemon installs it once it is free.
        if install && latest > current && settings.pending.is_none() && target(Some(&latest)).is_ok() {
            settings.now = true;
            tracing::info!("a device asked for aeond {latest}");
        }
        settings.save(home)?;
    }
    let settings = Settings::load(home);
    let cannot = target(settings.latest.as_ref().filter(|v| **v > current)).err();
    Ok(settings.state(&current, now_ms(), cannot))
}

/// `aeond update`: sets the mode, or checks for a newer release now and installs it. A daemon that
/// runs on this home installs it once it is free; with none running, the script starts at once.
pub async fn command(home: &Path, check_only: bool, mode: Option<Mode>) -> Result<()> {
    if let Some(mode) = mode {
        let mut settings = Settings::load(home);
        settings.mode = mode;
        settings.save(home)?;
        println!(
            "{}",
            match mode {
                Mode::Auto => "aeond checks for updates every six hours and installs them by itself",
                Mode::Check => "aeond checks for updates every six hours; `aeond update` installs them",
                Mode::Off => "aeond doesn't check for updates; `aeond update` checks and installs",
            }
        );
        return Ok(());
    }
    let current = Version::current();
    let latest = latest(&repo().0).await?;
    let log = home.join(LOG);
    let mut settings = Settings::load(home);
    settings.settle(&current, now_ms());
    settings.latest = Some(latest.clone());
    settings.checked_at_ms = Some(now_ms());
    if latest <= current {
        settings.save(home)?;
        println!("aeond {current} is up to date");
        return Ok(());
    }
    if check_only {
        settings.save(home)?;
        println!("aeond {latest} is out; this one is {current}");
        return Ok(());
    }
    if let Some(pending) = &settings.pending {
        settings.save(home)?;
        println!("aeond {} is being installed: {}", pending.to, log.display());
        return Ok(());
    }
    let target = target(Some(&latest))
        .map_err(|why| anyhow!("aeond {latest} is out, but this one can't update itself: {why}"))?;
    if daemon_runs(home) {
        settings.now = true;
        settings.save(home)?;
        println!("aeond {latest} goes in once the daemon runs nothing for a phone: {}", log.display());
    } else {
        settings.save(home)?;
        install(home, &latest, target).await?;
        println!("installing aeond {latest}: {}", log.display());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(text: &str) -> Version {
        Version::parse(text).unwrap()
    }

    #[test]
    fn versions_order_by_number_then_prerelease() {
        assert!(v("0.1.10") > v("0.1.9"), "by number, not by text");
        assert!(v("1.0.0") > v("0.99.99"));
        assert!(v("0.2.0") > v("0.2.0-rc.1"), "a release comes after its prereleases");
        assert!(v("0.2.0-rc.1") > v("0.1.9"));
        assert_eq!(v("v0.2.0"), v("0.2.0"), "a tag is the version with a v");
        assert_eq!(v("0.2.0-rc.1").to_string(), "0.2.0-rc.1");
        for bad in ["", "1.2", "1.2.3.4", "1.x.3", "0.2.0-", "latest"] {
            assert_eq!(Version::parse(bad), None, "{bad:?}");
        }
        // The build's own version must parse, or the daemon couldn't compare.
        Version::current();
    }

    #[test]
    fn the_latest_release_is_where_github_sends() {
        assert_eq!(tag_in("https://github.com/Lavmee/aeon/releases/tag/v0.2.0"), Some(v("0.2.0")));
        assert_eq!(tag_in("http://127.0.0.1:8000/releases/tag/v9.9.9?x=1"), Some(v("9.9.9")));
        // A repository without releases sends to its list of releases.
        assert_eq!(tag_in("https://github.com/Lavmee/aeon/releases"), None);
    }

    #[test]
    fn checksums_are_found_by_the_files_exact_name() {
        let sums = "aa11  Aeon-macos.zip\nbb22 *install.sh\ncc33  aeond-x86_64-linux.tar.gz\n";
        assert_eq!(checksum_of(sums, "install.sh"), Some("bb22"), "binary mode, `*name`");
        assert_eq!(checksum_of(sums, "Aeon-macos.zip"), Some("aa11"), "text mode, two spaces");
        assert_eq!(checksum_of(sums, "install"), None);
        assert_eq!(checksum_of("dd44  xinstall.sh\n", "install.sh"), None);
    }

    #[test]
    fn a_newer_release_goes_in_by_mode_unless_held_back() {
        let current = v("0.1.0");
        let now = 1_000_000;
        let newer = Settings { latest: Some(v("0.2.0")), ..Default::default() };
        assert_eq!(newer.wanted(&current, now), Some(&v("0.2.0")), "auto is the default");
        assert_eq!(Settings { latest: Some(v("0.1.0")), ..Default::default() }.wanted(&current, now), None);

        let check = Settings { mode: Mode::Check, ..newer };
        assert_eq!(check.wanted(&current, now), None, "check only tells");
        let asked = Settings { now: true, ..check };
        assert_eq!(asked.wanted(&current, now), Some(&v("0.2.0")), "`aeond update` installs in any mode");

        let failed = Settings {
            latest: Some(v("0.2.0")),
            failed: Some(Failed { version: v("0.2.0"), until_ms: now + 1 }),
            ..Default::default()
        };
        assert_eq!(failed.wanted(&current, now), None, "a failed release waits");
        assert_eq!(failed.wanted(&current, now + 1), Some(&v("0.2.0")), "then it is tried again");
        let asked = Settings { now: true, ..failed };
        assert_eq!(asked.wanted(&current, now), Some(&v("0.2.0")), "`aeond update` doesn't wait");

        let pending = Settings {
            latest: Some(v("0.2.0")),
            pending: Some(Pending { from: v("0.1.0"), to: v("0.2.0"), at_ms: now }),
            ..Default::default()
        };
        assert_eq!(pending.wanted(&current, now), None, "one install at a time");
    }

    #[test]
    fn an_install_ends_when_the_new_daemon_runs_or_after_an_hour() {
        let started = 1_000_000;
        let pending = || Settings {
            pending: Some(Pending { from: v("0.1.0"), to: v("0.2.0"), at_ms: started }),
            failed: Some(Failed { version: v("0.1.5"), until_ms: started }),
            ..Default::default()
        };

        let mut done = pending();
        assert_eq!(done.settle(&v("0.2.0"), started + 1), Some(Settled::Installed { from: v("0.1.0") }));
        assert_eq!((done.pending, done.failed), (None, None));

        let mut waiting = pending();
        assert_eq!(waiting.settle(&v("0.1.0"), started + GIVE_UP - 1), None, "the script may still wait for a run");
        assert!(waiting.pending.is_some());

        let mut gone = pending();
        let now = started + GIVE_UP;
        assert_eq!(gone.settle(&v("0.1.0"), now), Some(Settled::Failed { to: v("0.2.0") }));
        assert_eq!(gone.pending, None);
        assert_eq!(gone.failed, Some(Failed { version: v("0.2.0"), until_ms: now + AFTER_FAILURE }));
    }

    #[test]
    fn checks_follow_the_mode_and_the_last_check() {
        let at = 5_000_000;
        let checked = Settings { checked_at_ms: Some(at), ..Default::default() };
        assert!(!checked.due(at + CHECK_EVERY - 1));
        assert!(checked.due(at + CHECK_EVERY));
        assert!(Settings::default().due(0), "never checked");
        assert!(!Settings { mode: Mode::Off, ..Default::default() }.due(u64::MAX), "off never asks GitHub");
    }

    #[test]
    fn a_device_sees_a_release_queued_only_where_it_can_go_in() {
        let current = v("0.8.0");
        let now = 1_000_000;
        let newer = Settings { latest: Some(v("0.9.0")), checked_at_ms: Some(now), ..Default::default() };
        let auto = newer.state(&current, now, None);
        assert_eq!((auto.latest.as_deref(), auto.queued), (Some("0.9.0"), true), "auto installs it once free");
        assert!(!newer.state(&current, now, Some("it runs from elsewhere".into())).queued, "it can't replace itself");
        let check = Settings { mode: Mode::Check, ..newer }.state(&current, now, None);
        assert!(check.latest.is_some() && !check.queued, "check only tells");

        let behind = Settings {
            latest: Some(v("0.8.0")),
            failed: Some(Failed { version: v("0.7.0"), until_ms: now }),
            ..Default::default()
        };
        let state = behind.state(&current, now, None);
        assert_eq!((state.latest, state.failed), (None, None), "nothing newer than this daemon");
    }

    /// A folder of its own under the system's temporary one, removed when dropped.
    struct TempHome(PathBuf);

    impl TempHome {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("aeond-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TempHome {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// Serves the files by path as a release does, and `releases/latest` as GitHub sends it on.
    async fn releases(files: Vec<(String, Vec<u8>)>) -> String {
        use http_body_util::Full;
        use hyper::body::Bytes;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let repo = format!("http://{}", listener.local_addr().unwrap());
        let files = Arc::new(files);
        let tag = format!("{repo}/releases/tag/v9.9.9");
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let files = files.clone();
                let tag = tag.clone();
                tokio::spawn(async move {
                    let service = hyper::service::service_fn(move |req: hyper::Request<hyper::body::Incoming>| {
                        let mut res = hyper::Response::new(Full::new(Bytes::new()));
                        if req.uri().path() == "/releases/latest" {
                            *res.status_mut() = hyper::StatusCode::FOUND;
                            res.headers_mut().insert(hyper::header::LOCATION, tag.parse().unwrap());
                        } else if let Some((_, body)) = files.iter().find(|(path, _)| path == req.uri().path()) {
                            *res.body_mut() = Full::new(Bytes::from(body.clone()));
                        } else {
                            *res.status_mut() = hyper::StatusCode::NOT_FOUND;
                        }
                        async move { Ok::<_, std::convert::Infallible>(res) }
                    });
                    let io = hyper_util::rt::TokioIo::new(stream);
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(io, service).await;
                });
            }
        });
        repo
    }

    fn sha256(bytes: &[u8]) -> String {
        data_encoding::HEXLOWER.encode(ring::digest::digest(&ring::digest::SHA256, bytes).as_ref())
    }

    #[tokio::test]
    async fn the_script_is_taken_only_when_it_matches_the_releases_checksum() {
        let home = TempHome::new("fetch");
        let script = b"#!/bin/sh\necho the release's own\n".to_vec();
        let dir = "/releases/download/v9.9.9";
        let repo = releases(vec![
            (format!("{dir}/install.sh"), script.clone()),
            (format!("{dir}/SHA256SUMS"), format!("{}  install.sh\n", sha256(&script)).into_bytes()),
            ("/releases/download/v9.9.8/install.sh".into(), script.clone()),
            ("/releases/download/v9.9.8/SHA256SUMS".into(), format!("{}  install.sh\n", sha256(b"other")).into_bytes()),
        ])
        .await;

        assert_eq!(latest(&repo).await.unwrap(), v("9.9.9"));
        let path = fetch_script(&home.0, &repo, &v("9.9.9")).await.unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), [HEADER.as_bytes(), &script].concat(), "the script under its header");
        assert_eq!(std::fs::metadata(&path).unwrap().mode() & 0o777, 0o600, "only this user reads it");

        std::fs::remove_file(&path).unwrap();
        let err = fetch_script(&home.0, &repo, &v("9.9.8")).await.unwrap_err();
        assert!(err.to_string().contains("doesn't match"), "{err:#}");
        assert!(!path.exists(), "a script that doesn't match isn't kept");
        assert!(fetch_script(&home.0, &repo, &v("9.9.7")).await.is_err(), "no such release");
    }

    #[test]
    fn the_script_outlives_its_start_and_writes_to_the_log() {
        // The Mac's way: a process group of its own. On Linux it is systemd-run, which a test
        // can't take without starting units on the machine.
        if !cfg!(target_os = "macos") {
            return;
        }
        let home = TempHome::new("launch");
        let script = home.0.join(SCRIPT);
        std::fs::write(&script, [HEADER.as_bytes(), b"echo \"args: $*; base: $AEON_BASE_URL\"\n"].concat()).unwrap();
        launch(&home.0, &script, Target::Mac, &v("9.9.9"), Some("http://mirror".into())).unwrap();
        let log = home.0.join(LOG);
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        let text = loop {
            let text = std::fs::read_to_string(&log).unwrap_or_default();
            if text.contains("args:") || std::time::Instant::now() > deadline {
                break text;
            }
            std::thread::sleep(Duration::from_millis(50));
        };
        let current = Version::current();
        assert!(text.contains(&format!("aeond {current} → 9.9.9")), "the header: {text}");
        assert!(text.contains("args: ; base: http://mirror"), "the script's own output: {text}");
    }

    #[test]
    fn settings_read_as_written_and_default_to_auto() {
        let home = TempHome::new("settings");
        let dir = &home.0;
        assert_eq!(Settings::load(dir), Settings::default());
        assert_eq!(Settings::load(dir).mode, Mode::Auto);
        let settings = Settings {
            mode: Mode::Check,
            latest: Some(v("0.2.0")),
            pending: Some(Pending { from: v("0.1.0"), to: v("0.2.0"), at_ms: 7 }),
            ..Default::default()
        };
        settings.save(dir).unwrap();
        assert_eq!(Settings::load(dir), settings);
        let text = std::fs::read_to_string(dir.join(SETTINGS)).unwrap();
        assert!(text.contains(r#""mode": "check""#) && text.contains(r#""latest": "0.2.0""#), "{text}");
    }

    #[test]
    fn an_apps_version_is_its_short_version_string() {
        let home = TempHome::new("app-version");
        let app = home.0.join("Aeon.app");
        assert_eq!(app_version(&app), None, "no app");
        std::fs::create_dir_all(app.join("Contents")).unwrap();
        let plist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>\n\
            \t<key>CFBundleVersion</key>\n\t<string>0.7.0</string>\n\
            \t<key>CFBundleShortVersionString</key>\n\t<string>0.8.0</string>\n\
            \t<key>LSUIElement</key>\n\t<true/>\n</dict>\n</plist>\n";
        std::fs::write(app.join("Contents/Info.plist"), plist).unwrap();
        assert_eq!(app_version(&app), Some(v("0.8.0")), "the short version, not the build's");
        std::fs::write(app.join("Contents/Info.plist"), plist.replace("ShortVersionString", "Name")).unwrap();
        assert_eq!(app_version(&app), None, "an app that says no version");
    }

    #[test]
    fn an_app_with_a_folder_this_user_cant_change_cant_be_replaced() {
        use std::os::unix::fs::PermissionsExt;
        let home = TempHome::new("replaceable");
        let app = home.0.join("Aeon.app");
        let inner = app.join("Contents/MacOS");
        std::fs::create_dir_all(&inner).unwrap();
        std::fs::write(inner.join("aeond"), "").unwrap();
        assert!(replaceable(&app));
        // Root may change any folder: there is nothing to tell apart then.
        if std::fs::metadata(&home.0).unwrap().uid() == 0 {
            return;
        }
        std::fs::set_permissions(&inner, std::fs::Permissions::from_mode(0o555)).unwrap();
        let locked = replaceable(&app);
        std::fs::set_permissions(&inner, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(!locked, "rm -rf couldn't empty the folder deep inside");
        std::fs::set_permissions(&home.0, std::fs::Permissions::from_mode(0o555)).unwrap();
        let locked = replaceable(&app);
        std::fs::set_permissions(&home.0, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(!locked, "the app can't leave its folder");
    }
}
