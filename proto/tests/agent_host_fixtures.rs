//! What Aeon's host plugins (`dsh-plugin/`, `agy-plugin/`) write, read as the daemon's types.
//!
//! Each plugin's tests keep golden files of the records and frames it writes
//! (`<plugin>/test/fixtures`). Each must read here and write back the same: a field a plugin
//! writes that these types don't have, or a kind they read as `Unknown`, comes back different.

use std::path::{Path, PathBuf};

use aeon_proto::host::HostFrame;
use aeon_proto::timeline::Record;
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;

const PLUGINS: [&str; 2] = ["dsh-plugin", "agy-plugin"];

fn fixtures(plugin: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join(format!("../{plugin}/test/fixtures"))
}

/// Reads `path` as `T` and checks that it writes back as it was.
fn reads_as_written<T: DeserializeOwned + Serialize>(path: &Path) -> T {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let written: Value = serde_json::from_str(&text).unwrap();
    let read: T = serde_json::from_value(written.clone()).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    assert_eq!(serde_json::to_value(&read).unwrap(), written, "{} doesn't read as written", path.display());
    read
}

#[test]
fn the_plugins_records_are_the_timelines() {
    for plugin in PLUGINS {
        let dir = fixtures(plugin);
        let mut read = 0;
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.to_string_lossy().ends_with(".records.json") {
                let records: Vec<Record> = reads_as_written(&path);
                assert!(!records.is_empty());
                read += 1;
            }
        }
        assert!(read > 0, "no records in {}", dir.display());
    }
}

#[test]
fn the_plugins_frames_are_the_protocols() {
    for plugin in PLUGINS {
        let frames: Vec<HostFrame> = reads_as_written(&fixtures(plugin).join("frames.json"));
        assert!(
            matches!(frames.first(), Some(HostFrame::Hello { .. })),
            "{plugin}: a host speaks first with its hello"
        );
    }
}
