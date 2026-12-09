//! What the desktop app's sidebar pins, in its order. Claude's desktop app keeps a file for each of
//! its Code sessions, `claude-code-sessions/<account>/<organization>/local_<id>.json`, with the id
//! of the session's transcript (`cliSessionId`), whether it is pinned (`isStarred`) or archived,
//! its title, when it was made and last active, and the session it was started from
//! (`spawnedFrom`). Its settings (`claude_desktop_config.json`) say how each account's Pinned
//! section sorts (`dframe-code-sections`): by the last activity, the date made or the name. The
//! section shows the sessions started from a pinned one under it, sorted the same way, and side
//! chats (`/btw`) only when it is set to. An app without those sections keeps the Pinned order as
//! the person dragged it (`dframe-local-slice.pinnedOrder`), pins not there yet after the rest.
//!
//! The daemon only reads these, each again only once it changed: the app keeps them in memory and
//! would write over anything written here. A phone pins through the app itself, which a mod in one
//! of its sessions asks (`Request::Pin`); the app's id of the session, which its tools take, is
//! here. A session a client started gets its row from the app too, through the app's link
//! (`Sidebar::take_in`). The format is the app's own and not documented, so what reads differently counts as not
//! pinned, or as sorted by the app's default.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use aeon_proto::SessionInfo;
use serde_json::Value;

const SESSIONS_DIR: &str = "claude-code-sessions";
const CONFIG_FILE: &str = "claude_desktop_config.json";

pub struct Sidebar {
    /// The desktop app's own folder; `None` without the app.
    root: Option<PathBuf>,
    kept: Mutex<Kept>,
}

/// A session's row in the Pinned section.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pin {
    /// Its place among the section's rows, from 0.
    pub place: u32,
    /// The transcript of the session it is shown under, when it was started from one there.
    pub under: Option<String>,
}

/// What the sidebar shows, by the sessions' transcripts.
#[derive(Debug, Default)]
pub struct Shown {
    /// The rows of the Pinned section.
    pub pins: HashMap<String, Pin>,
    /// The app's id (`local_…`) of each session with a row of its own, pinned or not: what the
    /// app's tools take.
    pub rows: HashMap<String, String>,
}

impl Shown {
    /// Marks a session listed for a client with its row in the Pinned section, if it has one, and
    /// whether the sidebar shows it at all.
    pub fn mark(&self, info: &mut SessionInfo) {
        let pin = self.pins.get(&info.id);
        info.pinned = pin.map(|p| p.place);
        info.pinned_under = pin.and_then(|p| p.under.clone());
        info.in_sidebar = self.rows.contains_key(&info.id);
    }
}

#[derive(Default)]
struct Kept {
    files: HashMap<PathBuf, SessionKept>,
    config: Option<ConfigKept>,
}

/// A session file as last read.
struct SessionKept {
    stamp: Stamp,
    /// What the sidebar needs of it; `None` when it reads differently.
    session: Option<Session>,
}

/// What the sidebar needs of one of the app's sessions.
struct Session {
    /// The app's id, `local_…`.
    local: String,
    /// Its transcript's id.
    cli: String,
    /// `<account>/<organization>`: whose sidebar shows it.
    scope: String,
    starred: bool,
    archived: bool,
    title: String,
    created_ms: u64,
    active_ms: u64,
    /// The app's id of the session the sidebar shows it under.
    parent: Option<String>,
    /// A side chat (`/btw`), which the section hides unless it is set to show them.
    side_chat: bool,
    /// A run of a scheduled task: the sidebar shows it under its task, not as a row of its own.
    scheduled: bool,
}

/// The settings as last read.
struct ConfigKept {
    stamp: Stamp,
    /// How each account's Pinned section sorts; `None` for an app without sections.
    sorts: Option<HashMap<String, Sort>>,
    /// The app's ids of the pinned sessions as dragged, and in the order they were pinned.
    order: Vec<String>,
    starred: Vec<String>,
}

/// How a section sorts its rows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Sort {
    by: SortBy,
    /// Against the sort's own direction. The app keeps `false` for its default, which is newest
    /// first for dates and A to Z for names.
    reversed: bool,
    side_chats: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SortBy {
    Activity,
    Created,
    Name,
}

impl Default for Sort {
    fn default() -> Self {
        Self { by: SortBy::Activity, reversed: false, side_chats: false }
    }
}

impl Sort {
    fn read(section: &Value) -> Self {
        let by = match section["sortBy"].as_str() {
            Some("created") => SortBy::Created,
            Some("alpha") => SortBy::Name,
            _ => SortBy::Activity,
        };
        Self {
            by,
            reversed: section["ascending"].as_bool().unwrap_or(false),
            side_chats: section["show"]["sideChats"].as_bool().unwrap_or(false),
        }
    }

    fn compare(&self, a: &Session, b: &Session) -> Ordering {
        let order = match self.by {
            SortBy::Activity => b.active_ms.cmp(&a.active_ms),
            SortBy::Created => b.created_ms.cmp(&a.created_ms),
            SortBy::Name => a.title.to_lowercase().cmp(&b.title.to_lowercase()),
        };
        let order = if self.reversed { order.reverse() } else { order };
        order.then_with(|| a.local.cmp(&b.local))
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Stamp {
    modified: SystemTime,
    len: u64,
}

impl Stamp {
    fn of(path: &Path) -> Option<Stamp> {
        let meta = std::fs::metadata(path).ok()?;
        Some(Stamp { modified: meta.modified().ok()?, len: meta.len() })
    }
}

impl Sidebar {
    /// - Parameter root: the desktop app's folder, which holds its sessions and its settings.
    pub fn new(root: Option<PathBuf>) -> Self {
        Self { root, kept: Mutex::default() }
    }

    /// `~/Library/Application Support/Claude`, when the app keeps Code sessions there.
    pub fn default_root() -> Option<PathBuf> {
        let root = dirs::home_dir()?.join("Library/Application Support/Claude");
        root.join(SESSIONS_DIR).is_dir().then_some(root)
    }

    /// What to watch for the pins to change: the folder of session files, recursively, and the
    /// folder that holds the settings, by itself.
    pub fn watched(&self) -> Option<(PathBuf, PathBuf)> {
        self.root.as_ref().map(|root| (root.join(SESSIONS_DIR), root.clone()))
    }

    /// A file whose change may move a pin: a session file or the settings.
    pub fn is_watched_file(path: &Path) -> bool {
        path.file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| (n.starts_with("local_") && n.ends_with(".json")) || n == CONFIG_FILE)
    }

    /// What the sidebar shows now. An archived session it doesn't show, so it has no row. Blocking.
    pub fn shown(&self) -> Shown {
        let Some(root) = &self.root else { return Shown::default() };
        let mut kept = self.kept.lock().unwrap();
        kept.refresh(root);
        Shown { pins: kept.pins(), rows: kept.rows() }
    }

    /// Has the desktop app take in a session a client started, so that its sidebar shows it. The
    /// daemon runs such a session headless, and the app lists no transcript of a headless run
    /// (its `entrypoint` is `sdk-cli`); its link `claude://resume?session=<id>` imports one as a
    /// session of its own, on the same file, as its own Resume picker does, then opens it in its
    /// window and comes to the front. It starts no Claude for the session until a message is sent
    /// there. Only while the app runs: the link would start it.
    ///
    /// For once Claude has exited: the app doesn't import a session while a process is in a turn
    /// there, and a process the app started beside the headless one would fork the history.
    pub async fn take_in(&self, session: &str) {
        if self.root.is_none() || !cfg!(target_os = "macos") {
            return;
        }
        let Some(link) = import_link(session) else { return };
        if !app_runs().await {
            tracing::info!(%session, "Claude's desktop app isn't running: the session stays out of its sidebar");
            return;
        }
        // `-g` keeps Launch Services from bringing the app forward; the app's own handler of the
        // link still shows and focuses its window, and nothing in the link stops that.
        match tokio::process::Command::new("/usr/bin/open").args(["-g", &link]).status().await {
            Ok(status) if status.success() => tracing::info!(%session, "session handed to Claude's desktop app"),
            Ok(status) => tracing::warn!(%session, %status, "the session's link didn't open"),
            Err(error) => tracing::warn!(%session, %error, "the session's link didn't open"),
        }
    }
}

/// The desktop app's bundle id.
const APP_ID: &str = "com.anthropic.claudefordesktop";

/// The app's link that imports the session, for a session id that can't carry anything else into
/// the link.
fn import_link(session: &str) -> Option<String> {
    crate::sessions::is_valid_session_id(session).then(|| format!("claude://resume?session={session}"))
}

/// Whether the desktop app runs in this login session, as Launch Services knows it: `lsappinfo
/// find` names the app when it does, and says nothing when it doesn't.
async fn app_runs() -> bool {
    let found =
        tokio::process::Command::new("/usr/bin/lsappinfo").args(["find", &format!("bundleid={APP_ID}")]).output().await;
    found.is_ok_and(|out| out.status.success() && !out.stdout.trim_ascii().is_empty())
}

impl Kept {
    fn refresh(&mut self, root: &Path) {
        let mut seen = HashSet::new();
        for (path, scope) in session_files(&root.join(SESSIONS_DIR)) {
            let Some(stamp) = Stamp::of(&path) else { continue };
            seen.insert(path.clone());
            if self.files.get(&path).is_some_and(|k| k.stamp == stamp) {
                continue;
            }
            let session = read_session(&path, scope);
            self.files.insert(path, SessionKept { stamp, session });
        }
        self.files.retain(|path, _| seen.contains(path));

        let config = root.join(CONFIG_FILE);
        match Stamp::of(&config) {
            Some(stamp) if self.config.as_ref().is_some_and(|c| c.stamp == stamp) => {}
            Some(stamp) => {
                let prefs = std::fs::read(&config)
                    .ok()
                    .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
                    .map(|v| v["preferences"]["epitaxyPrefs"].clone())
                    .unwrap_or(Value::Null);
                let ids = |list: &Value| -> Vec<String> {
                    list.as_array()
                        .map(|a| {
                            a.iter()
                                .filter_map(Value::as_str)
                                .map(|s| s.strip_prefix("code:").unwrap_or(s).to_string())
                                .collect()
                        })
                        .unwrap_or_default()
                };
                let sorts = prefs["dframe-code-sections"].as_object().map(|scopes| {
                    scopes
                        .iter()
                        .filter_map(|(scope, sidebar)| {
                            let sections = sidebar["sections"].as_array()?;
                            let pinned = sections.iter().find(|s| s["kind"] == "pinned")?;
                            Some((scope.clone(), Sort::read(pinned)))
                        })
                        .collect()
                });
                self.config = Some(ConfigKept {
                    stamp,
                    sorts,
                    order: ids(&prefs["dframe-local-slice"]["pinnedOrder"]),
                    starred: ids(&prefs["starred-local-code-sessions"]),
                });
            }
            None => self.config = None,
        }
    }

    fn rows(&self) -> HashMap<String, String> {
        self.files
            .values()
            .filter_map(|k| k.session.as_ref())
            .filter(|s| !s.archived && !s.scheduled)
            .map(|s| (s.cli.clone(), s.local.clone()))
            .collect()
    }

    fn pins(&self) -> HashMap<String, Pin> {
        let shown: Vec<&Session> =
            self.files.values().filter_map(|k| k.session.as_ref()).filter(|s| !s.archived).collect();
        match self.config.as_ref().and_then(|c| c.sorts.as_ref()) {
            Some(sorts) => sorted_pins(&shown, sorts),
            None => dragged_pins(&shown, self.config.as_ref()),
        }
    }
}

/// The Pinned section of an app whose sections sort: each account's pins by its section's sort,
/// each followed by the sessions started from it, sorted the same way.
fn sorted_pins(shown: &[&Session], sorts: &HashMap<String, Sort>) -> HashMap<String, Pin> {
    let sort = |s: &Session| sorts.get(&s.scope).copied().unwrap_or_default();
    let mut children: HashMap<&str, Vec<&Session>> = HashMap::new();
    for &s in shown {
        if let Some(parent) = &s.parent
            && !s.starred
            && (!s.side_chat || sort(s).side_chats)
        {
            children.entry(parent.as_str()).or_default().push(s);
        }
    }
    let mut top: Vec<&Session> = shown.iter().copied().filter(|s| s.starred).collect();
    top.sort_by(|a, b| a.scope.cmp(&b.scope).then_with(|| sort(a).compare(a, b)));

    let mut pins = HashMap::new();
    let mut placed = HashSet::new();
    // Depth first, each row before the sessions under it; `placed` ends a loop of parents.
    let mut stack: Vec<(&Session, Option<&str>)> = top.into_iter().rev().map(|s| (s, None)).collect();
    while let Some((session, under)) = stack.pop() {
        if !placed.insert(session.local.as_str()) {
            continue;
        }
        let place = pins.len() as u32;
        pins.insert(session.cli.clone(), Pin { place, under: under.map(str::to_string) });
        if let Some(kids) = children.get_mut(session.local.as_str()) {
            let order = sort(session);
            kids.sort_by(|a, b| order.compare(a, b));
            stack.extend(kids.iter().rev().map(|kid| (*kid, Some(session.cli.as_str()))));
        }
    }
    pins
}

/// The Pinned section of an app without sections: as it was dragged, then pins not placed yet as
/// they were pinned, then any the settings don't name.
fn dragged_pins(shown: &[&Session], config: Option<&ConfigKept>) -> HashMap<String, Pin> {
    let pinned: HashMap<&str, &str> =
        shown.iter().filter(|s| s.starred).map(|s| (s.local.as_str(), s.cli.as_str())).collect();
    let mut rest: Vec<&str> = pinned.keys().copied().collect();
    rest.sort_unstable();
    let (order, starred) = config.map_or((&[][..], &[][..]), |c| (&c.order[..], &c.starred[..]));
    let mut pins = HashMap::new();
    for local in order.iter().map(String::as_str).chain(starred.iter().map(String::as_str)).chain(rest) {
        if let Some(cli) = pinned.get(local)
            && !pins.contains_key(*cli)
        {
            let place = pins.len() as u32;
            pins.insert(cli.to_string(), Pin { place, under: None });
        }
    }
    pins
}

/// A session file, by fields one by one: one the app writes differently leaves the rest readable.
fn read_session(path: &Path, scope: String) -> Option<Session> {
    let file: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    let text = |key: &str| file[key].as_str().map(str::to_string);
    let ms = |key: &str| file[key].as_u64().or_else(|| file[key].as_f64().map(|f| f as u64));
    let spawned = &file["spawnedFrom"];
    // Detached, the session stands on its own; moved under another, it is shown there.
    let detached = !matches!(file["lineageDetached"], Value::Null | Value::Bool(false));
    let parent = text("displayParentSessionId")
        .or_else(|| spawned["sessionId"].as_str().filter(|_| !detached).map(str::to_string));
    Some(Session {
        local: text("sessionId")?,
        cli: text("cliSessionId")?,
        scope,
        starred: file["isStarred"].as_bool().unwrap_or(false),
        archived: file["isArchived"].as_bool().unwrap_or(false),
        title: text("title").unwrap_or_default(),
        created_ms: ms("createdAt").unwrap_or(0),
        active_ms: ms("lastActivityAt").or_else(|| ms("createdAt")).unwrap_or(0),
        parent,
        side_chat: spawned["btw"].as_bool().unwrap_or(false),
        scheduled: text("scheduledTaskId").is_some(),
    })
}

/// `<dir>/<account>/<organization>/local_*.json`, each with its `<account>/<organization>`.
fn session_files(dir: &Path) -> Vec<(PathBuf, String)> {
    let children = |dir: &Path| -> Vec<PathBuf> {
        std::fs::read_dir(dir).map(|entries| entries.flatten().map(|e| e.path()).collect()).unwrap_or_default()
    };
    let name = |path: &Path| path.file_name().and_then(|n| n.to_str()).unwrap_or_default().to_string();
    let mut files = Vec::new();
    for account in children(dir).into_iter().filter(|p| p.is_dir()) {
        for organization in children(&account).into_iter().filter(|p| p.is_dir()) {
            let scope = format!("{}/{}", name(&account), name(&organization));
            for file in children(&organization) {
                if Sidebar::is_watched_file(&file) && name(&file) != CONFIG_FILE {
                    files.push((file, scope.clone()));
                }
            }
        }
    }
    files
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Desk {
        root: PathBuf,
        org: PathBuf,
    }

    impl Desk {
        fn new(name: &str) -> Self {
            let root = std::env::temp_dir().join(format!("aeon-sidebar-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&root);
            let org = root.join(SESSIONS_DIR).join("account/org");
            std::fs::create_dir_all(&org).unwrap();
            Self { root, org }
        }

        fn write(&self, name: &str, json: &str) {
            std::fs::write(self.org.join(name), json).unwrap();
        }

        /// A session `local_<id>` with the transcript `<id><id>`.
        fn session(&self, id: &str, fields: &str) {
            self.write(
                &format!("local_{id}.json"),
                &format!(r#"{{"sessionId":"local_{id}","cliSessionId":"{id}{id}","title":"{id}",{fields}}}"#),
            );
        }

        fn config(&self, prefs: &str) {
            std::fs::write(self.root.join(CONFIG_FILE), format!(r#"{{"preferences":{{"epitaxyPrefs":{{{prefs}}}}}}}"#))
                .unwrap();
        }
    }

    impl Drop for Desk {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    fn sections(pinned: &str) -> String {
        format!(
            r#""dframe-code-sections":{{"account/org":{{"sections":[{{"id":"pinned","kind":"pinned","v":2,{pinned}}},{{"id":"sessions","kind":"sessions","v":2,"sortBy":"alpha"}}]}}}}"#
        )
    }

    /// The section top to bottom: each transcript, after `>` the one it is under.
    fn rows(sidebar: &Sidebar) -> Vec<String> {
        let mut pins: Vec<(String, Pin)> = sidebar.shown().pins.into_iter().collect();
        pins.sort_by_key(|(_, pin)| pin.place);
        assert!(pins.iter().enumerate().all(|(n, (_, pin))| pin.place == n as u32), "places go 0, 1, 2…");
        pins.into_iter().map(|(id, pin)| pin.under.map_or(id.clone(), |under| format!("{id}>{under}"))).collect()
    }

    #[test]
    fn sorts_the_pins_as_their_section_does_and_shows_sessions_started_there_under_them() {
        let desk = Desk::new("sorted");
        desk.session("a", r#""isStarred":true,"createdAt":1,"lastActivityAt":10"#);
        desk.session("b", r#""isStarred":true,"createdAt":2,"lastActivityAt":30"#);
        desk.session("c", r#""isStarred":true,"createdAt":3"#);
        desk.session("d", r#""isStarred":true,"isArchived":true,"createdAt":4,"lastActivityAt":99"#);
        desk.session("e", r#""createdAt":5,"lastActivityAt":5,"spawnedFrom":{"sessionId":"local_a"}"#);
        desk.session("f", r#""createdAt":6,"lastActivityAt":6,"spawnedFrom":{"sessionId":"local_a"}"#);
        desk.session("g", r#""createdAt":7,"lastActivityAt":7,"spawnedFrom":{"sessionId":"local_f"}"#);
        desk.session("h", r#""createdAt":8,"lastActivityAt":8,"spawnedFrom":{"sessionId":"local_a","btw":true}"#);
        desk.session("i", r#""isArchived":true,"createdAt":9,"spawnedFrom":{"sessionId":"local_a"}"#);
        desk.session("j", r#""createdAt":10,"spawnedFrom":{"sessionId":"local_b"},"lineageDetached":true"#);
        desk.session("k", r#""createdAt":11,"spawnedFrom":{"sessionId":"local_x"},"displayParentSessionId":"local_b""#);
        // Dragged long ago: the section sorts, so the order no longer counts.
        desk.config(&format!(
            r#""dframe-local-slice":{{"pinnedOrder":["code:local_a","code:local_c","code:local_b"]}},{}"#,
            sections(r#""sortBy":"recency","ascending":false,"show":{"sideChats":false}"#)
        ));
        let sidebar = Sidebar::new(Some(desk.root.clone()));
        // Newest first; c, never active, counts from when it was made; under a pinned session the
        // sessions started from it and theirs, but not its side chat, nor one archived or detached.
        assert_eq!(rows(&sidebar), ["bb", "kk>bb", "aa", "ff>aa", "gg>ff", "ee>aa", "cc"]);

        // Activity in a, then the section sorted by name, A to Z, with side chats.
        desk.session("a", r#""isStarred":true,"createdAt":1,"lastActivityAt":400"#);
        desk.config(&sections(r#""sortBy":"alpha","ascending":false,"show":{"sideChats":true}"#));
        assert_eq!(rows(&sidebar), ["aa", "ee>aa", "ff>aa", "gg>ff", "hh>aa", "bb", "kk>bb", "cc"]);

        // By the date made, oldest first.
        desk.config(&sections(r#""sortBy":"created","ascending":true"#));
        assert_eq!(rows(&sidebar), ["aa", "ee>aa", "ff>aa", "gg>ff", "bb", "kk>bb", "cc"]);

        // Pinned itself, a session started from a pinned one is a row of its own.
        desk.session("f", r#""isStarred":true,"createdAt":6,"spawnedFrom":{"sessionId":"local_a"}"#);
        assert_eq!(rows(&sidebar), ["aa", "ee>aa", "bb", "kk>bb", "cc", "ff", "gg>ff"]);
    }

    #[test]
    fn an_app_without_sections_keeps_the_pins_as_dragged() {
        let desk = Desk::new("dragged");
        desk.session("a", r#""isStarred":true"#);
        desk.session("b", r#""isStarred":true"#);
        desk.session("c", r#""isStarred":true,"isArchived":true"#);
        desk.session("d", r#""isStarred":true"#);
        desk.session("e", r#""isStarred":false"#);
        desk.session("s", r#""spawnedFrom":{"sessionId":"local_a"}"#);
        desk.write("local_f.json", r#"{"cliSessionId": not json"#);
        desk.write("notes.json", r#"{"sessionId":"local_g","cliSessionId":"gggg","isStarred":true}"#);
        // Dragged: b before a; d pinned later and not dragged; e unpinned, still in the order.
        let config = |order: &str| {
            desk.config(&format!(
                r#""starred-local-code-sessions":["local_c","local_a","local_b","local_d"],"dframe-local-slice":{{"pinnedOrder":[{order}]}}"#
            ))
        };
        config(r#""code:local_e","code:local_b","code:local_a""#);
        let sidebar = Sidebar::new(Some(desk.root.clone()));
        assert_eq!(rows(&sidebar), ["bb", "aa", "dd"]);

        // Dragged again, beside a session gone; then b unpinned on the Mac.
        config(r#""code:local_d","code:local_gone","code:local_a","code:local_b""#);
        assert_eq!(rows(&sidebar), ["dd", "aa", "bb"]);
        desk.session("b", r#""isStarred":false"#);
        assert_eq!(rows(&sidebar), ["dd", "aa"]);

        // Without the settings the pins still count, in an order of their own.
        std::fs::remove_file(desk.root.join(CONFIG_FILE)).unwrap();
        assert_eq!(sidebar.shown().pins.len(), 2);
        assert!(Sidebar::new(None).shown().pins.is_empty());
    }

    #[test]
    fn only_a_session_with_a_row_of_its_own_can_be_pinned_and_by_the_apps_id() {
        let desk = Desk::new("rows");
        desk.session("a", r#""isStarred":true"#);
        desk.session("b", r#""spawnedFrom":{"sessionId":"local_a","btw":true}"#);
        desk.session("c", r#""isArchived":true"#);
        desk.session("d", r#""scheduledTaskId":"task""#);
        desk.session("e", r#""scheduledTaskId":null"#);
        let shown = Sidebar::new(Some(desk.root.clone())).shown();
        let mut rows: Vec<(&str, &str)> = shown.rows.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
        rows.sort_unstable();
        // The app's tools refuse an archived session and a scheduled task's run.
        assert_eq!(rows, [("aa", "local_a"), ("bb", "local_b"), ("ee", "local_e")]);

        let info = |id: &str| -> SessionInfo {
            serde_json::from_value(serde_json::json!({"id": id, "project": "p", "cwd": null, "title": null,
                "last_prompt": null, "git_branch": null, "entrypoint": null, "updated_at_ms": 0, "size_bytes": 0,
                "running": false}))
            .unwrap()
        };
        let (mut pinned, mut archived, mut terminal) = (info("aa"), info("cc"), info("zz"));
        for session in [&mut pinned, &mut archived, &mut terminal] {
            shown.mark(session);
        }
        assert!(pinned.in_sidebar && pinned.pinned == Some(0));
        assert!(!archived.in_sidebar && archived.pinned.is_none());
        assert!(!terminal.in_sidebar, "a session the app never had");
    }

    #[test]
    fn the_import_link_carries_the_session_id_and_nothing_else() {
        let id = "0f9a3c2e-5b1d-4e7a-9c3b-2d8e6f1a4b70";
        assert_eq!(import_link(id).as_deref(), Some("claude://resume?session=0f9a3c2e-5b1d-4e7a-9c3b-2d8e6f1a4b70"));
        // Another parameter, a fragment or a path in the id would reach the app's link handler.
        for id in ["", "abc&folder=/tmp", "abc#x", "../abc", "abc def"] {
            assert_eq!(import_link(id), None, "{id:?}");
        }
    }
}
