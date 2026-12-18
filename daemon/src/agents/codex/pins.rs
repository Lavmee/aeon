//! Desktop keeps its sidebar order separately from App Server's list of threads.
//! Only give a position to a thread App Server lists for this account.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use serde::Deserialize;
use tokio::process::Command;

use super::Session;

#[derive(Default)]
pub(super) struct Pins {
    source: Option<(PathBuf, SystemTime, Option<SystemTime>)>,
    order: Vec<String>,
}

impl Pins {
    /// Desktop can replace the store or briefly hold its lock. Keep the last good
    /// order on a failed read and try again on the next poll.
    pub(super) async fn refresh(&mut self, home: &Path) {
        let db = home.join(".codex-global-state.sqlite");
        let (path, wal, database) = match db.try_exists() {
            Ok(true) => (db, modified(&home.join(".codex-global-state.sqlite-wal")), true),
            Ok(false) => (home.join(".codex-global-state.json"), None, false),
            Err(_) => return,
        };
        let Some(time) = modified(&path) else { return };
        let source = (path, time, wal);
        if self.source.as_ref() == Some(&source) {
            return;
        }
        let order = if database {
            sqlite(&source.0).await
        } else {
            tokio::fs::read(&source.0).await.ok().and_then(|bytes| legacy(&bytes))
        };
        if let Some(order) = order {
            self.order = order;
            self.source = Some(source);
        }
    }

    /// A drag or an unpin needn't change the thread's timestamp. Include threads
    /// outside the most recent page and clear positions Desktop no longer lists.
    pub(super) fn apply(&self, sessions: &mut HashMap<String, Session>) -> Vec<String> {
        let mut places = HashMap::new();
        for id in &self.order {
            if sessions.contains_key(id) {
                let next = places.len() as u32;
                places.entry(id.as_str()).or_insert(next);
            }
        }
        let mut changed = Vec::new();
        for (id, s) in sessions {
            let place = places.get(id.as_str()).copied();
            if s.info.pinned != place {
                s.info.pinned = place;
                changed.push(id.clone());
            }
        }
        changed
    }
}

fn modified(path: &Path) -> Option<SystemTime> {
    path.metadata().ok()?.modified().ok()
}

async fn sqlite(path: &Path) -> Option<Vec<String>> {
    // Use the system SQLite shell without loading the user's startup commands.
    // The JSON file can survive migration with an obsolete list of pins.
    let mut command = Command::new("/usr/bin/sqlite3");
    command
        .kill_on_drop(true)
        .args(["-batch", "-readonly", "-safe", "-init", "/dev/null"])
        .arg(path)
        .arg("SELECT value FROM settings WHERE scope = 'global' AND key = 'pinned-thread-ids'");
    let output = tokio::time::timeout(Duration::from_secs(1), command.output()).await.ok()?.ok()?;
    if !output.status.success() {
        return None;
    }
    if output.stdout.is_empty() {
        return Some(Vec::new());
    }
    serde_json::from_slice(&output.stdout).ok()
}

fn legacy(bytes: &[u8]) -> Option<Vec<String>> {
    #[derive(Deserialize)]
    struct State {
        #[serde(default, rename = "pinned-thread-ids")]
        order: Vec<String>,
    }
    serde_json::from_slice::<State>(bytes).ok().map(|s| s.order)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_sidebar_order_includes_old_threads_and_clears_removed_pins() {
        let mut sessions: HashMap<_, _> =
            ["recent", "older", "other"].map(|id| (id.to_string(), Session::default())).into();
        let mut pins = Pins {
            order: legacy(br#"{"pinned-thread-ids":["unknown","older","older","recent"]}"#).unwrap(),
            ..Default::default()
        };
        assert_eq!(pins.apply(&mut sessions).len(), 2);
        assert_eq!(sessions["older"].info.pinned, Some(0));
        assert_eq!(sessions["recent"].info.pinned, Some(1));
        assert_eq!(sessions["other"].info.pinned, None);
        assert!(pins.apply(&mut sessions).is_empty());
        pins.order.reverse();
        assert_eq!(pins.apply(&mut sessions).len(), 2);
        assert_eq!(sessions["recent"].info.pinned, Some(0));
        assert_eq!(sessions["older"].info.pinned, Some(1));
        pins.order.truncate(1);
        assert_eq!(pins.apply(&mut sessions), ["older"]);
        assert_eq!(sessions["older"].info.pinned, None);
        pins.order.clear();
        assert_eq!(pins.apply(&mut sessions), ["recent"]);
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn sqlite_supersedes_legacy_pins_and_a_bad_read_keeps_the_last_order() {
        let home = std::env::temp_dir().join(format!("aeon-codex-pins-{}", crate::server::new_uuid().unwrap()));
        std::fs::create_dir(&home).unwrap();
        std::fs::write(home.join(".codex-global-state.json"), br#"{"pinned-thread-ids":["stale"]}"#).unwrap();
        let mut pins = Pins::default();
        pins.refresh(&home).await;
        assert_eq!(pins.order, ["stale"]);
        let db = home.join(".codex-global-state.sqlite");
        for (sql, expected) in [
            (
                r#"CREATE TABLE settings(scope,key,value);
                INSERT INTO settings VALUES ('other','pinned-thread-ids','["wrong"]'),
                ('global','pinned-thread-ids','["b","a"]')"#,
                vec!["b", "a"],
            ),
            ("UPDATE settings SET value='invalid'", vec!["b", "a"]),
            (r#"UPDATE settings SET value='["a","b"]'"#, vec!["a", "b"]),
            ("DELETE FROM settings", vec![]),
        ] {
            let status = Command::new("/usr/bin/sqlite3")
                .args(["-batch", "-init", "/dev/null"])
                .arg(&db)
                .arg(sql)
                .status()
                .await
                .unwrap();
            assert!(status.success());
            pins.refresh(&home).await;
            assert_eq!(pins.order, expected);
        }
        std::fs::remove_dir_all(home).unwrap();
    }
}
