//! What the desktop app's sidebar pins, in its order. Claude's desktop app keeps a file for each of
//! its Code sessions, `claude-code-sessions/<account>/<organization>/local_<id>.json`, with the id
//! of the session's transcript (`cliSessionId`), whether it is pinned (`isStarred`) and whether it
//! is archived; the order of its Pinned section, which the person sets by dragging, is a list in
//! its settings (`claude_desktop_config.json`, `dframe-local-slice.pinnedOrder`), and a pin not
//! in it yet comes after the rest. The daemon only reads these, each again only once it changed:
//! the app keeps them in memory and would write over anything written here. The format is the
//! app's own and not documented, so what reads differently counts as not pinned, or as unordered.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use serde::Deserialize;
use serde_json::Value;

const SESSIONS_DIR: &str = "claude-code-sessions";
const CONFIG_FILE: &str = "claude_desktop_config.json";

pub struct Sidebar {
    /// The desktop app's own folder; `None` without the app.
    root: Option<PathBuf>,
    kept: Mutex<Kept>,
}

#[derive(Default)]
struct Kept {
    files: HashMap<PathBuf, SessionKept>,
    config: Option<ConfigKept>,
}

/// A session file as last read.
struct SessionKept {
    stamp: Stamp,
    /// The app's id of the session and its transcript's, when it is pinned and not archived.
    pinned: Option<(String, String)>,
}

/// The settings as last read: the app's ids of the pinned sessions in the sidebar's order, and in
/// the order they were pinned.
struct ConfigKept {
    stamp: Stamp,
    order: Vec<String>,
    starred: Vec<String>,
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

#[derive(Deserialize)]
struct SessionFile {
    #[serde(rename = "sessionId")]
    session_id: Option<String>,
    #[serde(rename = "cliSessionId")]
    cli_session_id: Option<String>,
    #[serde(rename = "isStarred", default)]
    is_starred: bool,
    #[serde(rename = "isArchived", default)]
    is_archived: bool,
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

    /// The transcripts of the sessions pinned in the sidebar, each with its place there from 0. An
    /// archived one the sidebar doesn't show, so it has none. Blocking.
    pub fn pinned(&self) -> HashMap<String, u32> {
        let Some(root) = &self.root else { return HashMap::new() };
        let mut kept = self.kept.lock().unwrap();
        kept.refresh(root);
        kept.places()
    }
}

impl Kept {
    fn refresh(&mut self, root: &Path) {
        let mut seen = HashSet::new();
        for path in session_files(&root.join(SESSIONS_DIR)) {
            let Some(stamp) = Stamp::of(&path) else { continue };
            seen.insert(path.clone());
            if self.files.get(&path).is_some_and(|k| k.stamp == stamp) {
                continue;
            }
            let pinned = std::fs::read(&path)
                .ok()
                .and_then(|bytes| serde_json::from_slice::<SessionFile>(&bytes).ok())
                .filter(|f| f.is_starred && !f.is_archived)
                .and_then(|f| Some((f.session_id?, f.cli_session_id?)));
            self.files.insert(path, SessionKept { stamp, pinned });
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
                self.config = Some(ConfigKept {
                    stamp,
                    order: ids(&prefs["dframe-local-slice"]["pinnedOrder"]),
                    starred: ids(&prefs["starred-local-code-sessions"]),
                });
            }
            None => self.config = None,
        }
    }

    /// The sidebar's order: as it was dragged, then pins not placed yet as they were pinned, then
    /// any the settings don't name.
    fn places(&self) -> HashMap<String, u32> {
        let pinned: HashMap<&str, &str> = self
            .files
            .values()
            .filter_map(|k| k.pinned.as_ref())
            .map(|(local, cli)| (local.as_str(), cli.as_str()))
            .collect();
        let mut rest: Vec<&str> = pinned.keys().copied().collect();
        rest.sort_unstable();
        let (order, starred) = self.config.as_ref().map_or((&[][..], &[][..]), |c| (&c.order[..], &c.starred[..]));
        let mut places = HashMap::new();
        for local in order.iter().map(String::as_str).chain(starred.iter().map(String::as_str)).chain(rest) {
            if let Some(cli) = pinned.get(local)
                && !places.contains_key(*cli)
            {
                places.insert(cli.to_string(), places.len() as u32);
            }
        }
        places
    }
}

/// `<dir>/<account>/<organization>/local_*.json`.
fn session_files(dir: &Path) -> Vec<PathBuf> {
    let children = |dir: &Path| -> Vec<PathBuf> {
        std::fs::read_dir(dir).map(|entries| entries.flatten().map(|e| e.path()).collect()).unwrap_or_default()
    };
    children(dir)
        .into_iter()
        .filter(|p| p.is_dir())
        .flat_map(|account| children(&account))
        .filter(|p| p.is_dir())
        .flat_map(|organization| children(&organization))
        .filter(|p| {
            p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with("local_") && n.ends_with(".json"))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(local: &str, cli: &str, starred: bool, archived: bool) -> String {
        format!(
            r#"{{"sessionId":"{local}","cliSessionId":"{cli}","isStarred":{starred},"isArchived":{archived},"title":"x"}}"#
        )
    }

    #[test]
    fn reads_the_pins_in_the_sidebars_order_and_follows_their_changes() {
        let root = std::env::temp_dir().join(format!("ccr-sidebar-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let org = root.join(SESSIONS_DIR).join("account/org");
        std::fs::create_dir_all(&org).unwrap();
        let write = |name: &str, json: &str| std::fs::write(org.join(name), json).unwrap();
        write("local_a.json", &session("local_a", "aaaa", true, false));
        write("local_b.json", &session("local_b", "bbbb", true, false));
        write("local_c.json", &session("local_c", "cccc", true, true));
        write("local_d.json", &session("local_d", "dddd", true, false));
        write("local_e.json", &session("local_e", "eeee", false, false));
        write("local_f.json", r#"{"cliSessionId": not json"#);
        write("notes.json", &session("local_g", "gggg", true, false));
        // Dragged: b before a; d pinned later and not dragged; e unpinned, still in the order.
        let config = |order: &str| {
            let json = format!(
                r#"{{"preferences":{{"epitaxyPrefs":{{"starred-local-code-sessions":["local_c","local_a","local_b","local_d"],"dframe-local-slice":{{"pinnedOrder":[{order}]}}}}}}}}"#
            );
            std::fs::write(root.join(CONFIG_FILE), json).unwrap();
        };
        config(r#""code:local_e","code:local_b","code:local_a""#);
        let sidebar = Sidebar::new(Some(root.clone()));
        let places =
            |pairs: &[(&str, u32)]| pairs.iter().map(|(id, n)| (id.to_string(), *n)).collect::<HashMap<_, _>>();
        assert_eq!(sidebar.pinned(), places(&[("bbbb", 0), ("aaaa", 1), ("dddd", 2)]));

        // Dragged again, beside a session gone; then b unpinned on the Mac.
        config(r#""code:local_d","code:local_gone","code:local_a","code:local_b""#);
        assert_eq!(sidebar.pinned(), places(&[("dddd", 0), ("aaaa", 1), ("bbbb", 2)]));
        write("local_b.json", &session("local_b", "bbbb", false, false));
        assert_eq!(sidebar.pinned(), places(&[("dddd", 0), ("aaaa", 1)]));

        // Without the settings the pins still count, in an order of their own.
        std::fs::remove_file(root.join(CONFIG_FILE)).unwrap();
        assert_eq!(sidebar.pinned().len(), 2);
        assert!(Sidebar::new(None).pinned().is_empty());
        std::fs::remove_dir_all(&root).unwrap();
    }
}
