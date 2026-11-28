//! One watch over `~/.claude/projects` for the whole daemon, by the system's file events: a
//! transcript written wakes the phones that follow it and the session lists phones watch, in place
//! of each of them reading the disk again every few hundred milliseconds. Runs starting and ending
//! count as changes too, and so does a session file of the desktop app written: a pin there.

use std::path::{Path, PathBuf};

use notify::{EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use tokio::sync::watch;

use crate::sidebar::Sidebar;

pub struct Changes {
    tx: watch::Sender<u64>,
    /// Kept for as long as the daemon runs; `None` when the system's events can't be had, and
    /// readers fall back to looking now and then.
    _watcher: Option<RecommendedWatcher>,
}

impl Changes {
    /// - Parameter sidebar: the desktop app's session files, watched recursively, and the folder
    ///   of its settings, by itself, when it is installed.
    pub fn start(projects_dir: &Path, sidebar: Option<(PathBuf, PathBuf)>) -> Self {
        let (tx, _) = watch::channel(0u64);
        let sender = tx.clone();
        let watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            let Ok(event) = event else { return };
            if matches!(event.kind, EventKind::Access(_)) {
                return;
            }
            if event.paths.iter().any(|p| p.extension().is_some_and(|e| e == "jsonl") || Sidebar::is_watched_file(p)) {
                sender.send_modify(|n| *n = n.wrapping_add(1));
            }
        })
        .and_then(|mut watcher| {
            watcher.watch(projects_dir, RecursiveMode::Recursive)?;
            // Without them pins still come, with the next transcript written.
            if let Some((sessions, settings)) = &sidebar {
                for (dir, mode) in [(sessions, RecursiveMode::Recursive), (settings, RecursiveMode::NonRecursive)] {
                    if let Err(e) = watcher.watch(dir, mode) {
                        tracing::warn!("watching {}: {e:#}", dir.display());
                    }
                }
            }
            Ok(watcher)
        });
        match watcher {
            Ok(watcher) => Self { tx, _watcher: Some(watcher) },
            Err(e) => {
                tracing::warn!(
                    "watching {}: {e:#}; transcripts are looked at now and then instead",
                    projects_dir.display()
                );
                Self { tx, _watcher: None }
            }
        }
    }

    /// Changes from now on.
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.tx.subscribe()
    }

    /// Something phones see changed that isn't a file: a run started or ended.
    pub fn touch(&self) {
        self.tx.send_modify(|n| *n = n.wrapping_add(1));
    }
}
