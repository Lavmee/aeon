//! Folders for a new session on the paired computer.

use std::fs;
use std::path::Path;

use anyhow::{Context, Result, ensure};

/// Only open the folder the person chose. Walking the tree can prompt for access to other folders
/// on macOS. Keep the path through a symlink so going up leads back to the folder it was in.
pub fn list(path: Option<String>) -> Result<(String, Vec<String>)> {
    let path = match path {
        Some(path) => path,
        None => dirs::home_dir().and_then(|p| p.into_os_string().into_string().ok()).context("No home folder")?,
    };
    ensure!(Path::new(&path).is_absolute(), "Expected an absolute folder path");
    let mut folders = Vec::new();
    for entry in fs::read_dir(&path)? {
        let entry = entry?;
        let Ok(kind) = entry.file_type() else { continue };
        if (kind.is_dir() || kind.is_symlink() && entry.path().is_dir())
            && let Ok(name) = entry.file_name().into_string()
        {
            folders.push(name);
        }
    }
    folders.sort_unstable();
    Ok((path, folders))
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::symlink;

    use super::*;

    #[test]
    fn only_immediate_folders_and_links_to_folders() {
        let root = std::env::temp_dir().join(format!("aeond-folders-{}", std::process::id()));
        fs::create_dir_all(root.join("My project/child")).unwrap();
        fs::create_dir(root.join(".hidden")).unwrap();
        fs::write(root.join("file"), "text").unwrap();
        symlink("My project", root.join("link")).unwrap();
        symlink("file", root.join("shortcut")).unwrap();
        symlink("missing", root.join("broken")).unwrap();
        let open = |name: &str| list(Some(root.join(name).to_str().unwrap().to_owned()));
        assert_eq!(open("").unwrap().1, [".hidden", "My project", "link"]);
        let (path, names) = open("link").unwrap();
        assert_eq!(Path::new(&path), root.join("link"));
        assert_eq!(names, ["child"]);
        assert!(open("link/child").unwrap().1.is_empty());
        assert!(open("file").is_err());
        assert!(list(Some("relative".into())).is_err());
        fs::remove_dir_all(root).unwrap();
    }
}
