//! Files a phone sends for a message to name (`Request::Upload`). Each is kept in a folder of its
//! own under `<home>/uploads`, by the name the phone gave it: every Claude this daemon starts may
//! read there (`--add-dir`), and the cc-remote mod lets a session open on the Mac read there
//! without asking. A week later they are gone.

use std::fs;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result, ensure};
use cc_remote_proto::MAX_UPLOAD_BYTES;

/// How long an upload is kept: long enough for the session that names it to read it again.
const KEEP: Duration = Duration::from_secs(7 * 24 * 3600);

pub fn dir(home: &Path) -> PathBuf {
    home.join("uploads")
}

/// Writes the file and returns where it is.
pub fn save(home: &Path, name: &str, data: &[u8]) -> Result<PathBuf> {
    ensure!(!data.is_empty(), "the file is empty");
    ensure!(data.len() <= MAX_UPLOAD_BYTES, "the file is larger than {} MB", MAX_UPLOAD_BYTES / 1024 / 1024);
    prune(home);
    let mut id = [0u8; 6];
    getrandom::fill(&mut id).context("no randomness")?;
    let folder = dir(home).join(data_encoding::HEXLOWER.encode(&id));
    fs::DirBuilder::new().recursive(true).mode(0o700).create(&folder)?;
    let path = folder.join(safe_name(name));
    let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?;
    file.write_all(data)?;
    Ok(path)
}

/// Removes uploads older than `KEEP`. Best effort: a folder that can't go stays for next time.
pub fn prune(home: &Path) {
    let Ok(entries) = fs::read_dir(dir(home)) else { return };
    let now = SystemTime::now();
    for entry in entries.flatten() {
        let old = entry
            .metadata()
            .and_then(|m| m.modified())
            .is_ok_and(|modified| now.duration_since(modified).unwrap_or_default() > KEEP);
        if old {
            let _ = fs::remove_dir_all(entry.path());
        }
    }
}

/// The name's last component, without what a shell or a path would read into it, and short
/// enough for any file system; its extension kept, which says what the file is.
fn safe_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or_default();
    let mut clean: String = base
        .chars()
        .map(|c| if c.is_control() || matches!(c, ':' | '"' | '`' | '$' | '\'') { '_' } else { c })
        .collect();
    clean = clean.trim().trim_start_matches('.').to_string();
    if clean.is_empty() {
        return "file".to_string();
    }
    if clean.len() > 120 {
        let ext = Path::new(&clean).extension().and_then(|e| e.to_str()).filter(|e| e.len() <= 10).map(str::to_string);
        let mut cut = 100;
        while !clean.is_char_boundary(cut) {
            cut -= 1;
        }
        clean.truncate(cut);
        if let Some(ext) = ext {
            clean = format!("{clean}.{ext}");
        }
    }
    clean
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_kept_safe() {
        assert_eq!(safe_name("IMG_0001.HEIC"), "IMG_0001.HEIC");
        assert_eq!(safe_name("../../etc/passwd"), "passwd");
        assert_eq!(safe_name("a\\b\\..\\c.txt"), "c.txt");
        assert_eq!(safe_name(".env"), "env");
        assert_eq!(safe_name("  "), "file");
        assert_eq!(safe_name("Отчёт: $HOME.pdf"), "Отчёт_ _HOME.pdf");
        let long = format!("{}.png", "я".repeat(100));
        let kept = safe_name(&long);
        assert!(kept.len() <= 120 && kept.ends_with(".png"), "{kept}");
    }

    #[test]
    fn saves_into_a_folder_of_its_own() {
        let home = std::env::temp_dir().join(format!("cc-remoted-uploads-{}", std::process::id()));
        let a = save(&home, "photo.jpg", b"one").unwrap();
        let b = save(&home, "photo.jpg", b"two").unwrap();
        assert_ne!(a, b);
        assert!(a.starts_with(dir(&home)));
        assert_eq!(fs::read(&b).unwrap(), b"two");
        assert!(save(&home, "empty", b"").is_err());
        fs::remove_dir_all(&home).unwrap();
    }
}
