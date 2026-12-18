//! Codex Desktop and App Server share a built-in section with a stable ID.
//! Only give a position to a thread App Server lists for this account.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use serde::Deserialize;
use tokio::process::Command;

use aeon_proto::PinPosition;
use aeon_proto::host::HostFrame;
use anyhow::{Context, Result, ensure};
use serde_json::json;

use super::{Host, Rpc, Session, string};

// Codex reserves this ID even in an empty home. A user section can also be named
// "Pinned", so never choose the destination by its display name.
const PINNED: &str = "01984de2-8f74-7c91-a3b2-5c5e937cf318";

async fn ordered(rpc: &mut Rpc) -> Result<Vec<String>> {
    let params = json!({"sectionId":PINNED, "sortKey":"section_position", "limit":100,
        "currentAccountOnly":true, "modelProviders":[], "useStateDbOnly":true,
        "sourceKinds":["cli","vscode","appServer","exec"]});
    rpc.pages("thread/list", params)
        .await?
        .iter()
        .map(|t| {
            ensure!(t["section"]["id"] == PINNED, "Codex did not filter the pinned section");
            string(&t["id"]).context("missing pinned thread ID")
        })
        .collect()
}

impl Host {
    /// Desktop on private pipes can move pins without sending us notifications.
    /// Older versions have a local sidebar but no section API to change it.
    pub(super) async fn read_pins(&mut self, home: Option<&Path>, full: bool) {
        let supported = self.pins.writable
            || (full
                && self
                    .rpc
                    .pages("threadSection/list", json!({"limit":100}))
                    .await
                    .is_ok_and(|sections| sections.iter().any(|s| s["id"] == PINNED)));
        if supported {
            match ordered(&mut self.rpc).await {
                Ok(order) => {
                    self.pins.writable = true;
                    self.pins.order = order;
                }
                Err(error) => tracing::debug!(%error, "Codex pins unavailable"),
            }
        }
        if !self.pins.writable
            && let Some(home) = home
        {
            self.pins.refresh(home).await;
        }
    }

    async fn publish_pins(&mut self) -> Result<()> {
        let changed = self.pins.apply(&mut self.sessions);
        if !changed.is_empty() {
            let sessions = changed.iter().map(|id| self.sessions[id].info.clone()).collect();
            self.send(HostFrame::Sessions { sessions, removed: Vec::new(), full: false }).await?;
        }
        Ok(())
    }

    pub(super) async fn pin(&mut self, id: &str, pinned: bool, position: Option<PinPosition>) -> Result<()> {
        ensure!(self.pins.writable && self.sessions.contains_key(id), "Codex pinning unavailable");
        ensure!(pinned || position.is_none(), "Cannot move and unpin together");
        // An old phone page may outlive a change of account, archive or move to a
        // custom section. Check the source again before removing any membership.
        let params = json!({"includedThreadIds":[id], "currentAccountOnly":true, "modelProviders":[],
            "sourceKinds":["cli","vscode","appServer","exec"], "useStateDbOnly":true, "limit":1});
        let result = self.rpc.call("thread/list", params).await?;
        let thread = &result["data"][0];
        ensure!(thread["id"] == id && thread["ephemeral"] != true, "Codex chat unavailable");
        let was_pinned = thread["section"]["id"] == PINNED;
        let before = if let Some(position) = position {
            ensure!(was_pinned, "This Codex chat is no longer pinned");
            if let Some(next) = &position.before {
                ensure!(
                    next != id && self.sessions.contains_key(next) && ordered(&mut self.rpc).await?.contains(next),
                    "Choose another pinned Codex chat"
                );
            }
            position.before
        } else if was_pinned == pinned {
            self.pins.order = ordered(&mut self.rpc).await?;
            return self.publish_pins().await;
        } else {
            None
        };
        self.rpc
            .call(
                "thread/section/move",
                json!({
                    "threadId":id, "sectionId":pinned.then_some(PINNED), "beforeThreadId":before
                }),
            )
            .await?;
        self.pins.order = ordered(&mut self.rpc).await?;
        self.publish_pins().await?;
        let order = &self.pins.order;
        let index = order.iter().position(|item| item == id);
        ensure!(index.is_some() == pinned, "Codex did not confirm this pin change");
        if let Some(i) = index {
            ensure!(order.get(i + 1) == before.as_ref(), "The pinned order changed in Codex");
        }
        Ok(())
    }
}

#[derive(Default)]
pub(super) struct Pins {
    source: Option<(PathBuf, SystemTime, Option<SystemTime>)>,
    order: Vec<String>,
    writable: bool,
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
            if s.info.pinned != place || s.info.can_pin != self.writable {
                s.info.can_pin = self.writable;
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
