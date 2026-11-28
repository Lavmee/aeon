//! Reads Claude Code session transcripts from `~/.claude/projects/<project>/<id>.jsonl`.
//! Desktop-app sessions, CLI sessions and SDK sessions all land there.

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};

use crate::light;

/// How much of a file's head is read for its working directory.
const PEEK_BYTES: u64 = 512 * 1024;

pub fn is_valid_session_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

pub fn find_session_file(projects_dir: &Path, session_id: &str) -> Result<PathBuf> {
    if !is_valid_session_id(session_id) {
        bail!("invalid session id");
    }
    let file_name = format!("{session_id}.jsonl");
    for project in std::fs::read_dir(projects_dir).context("reading projects dir")? {
        let candidate = project?.path().join(&file_name);
        if candidate.is_file() {
            return Ok(candidate);
        }
    }
    bail!("session {session_id} not found")
}

/// Follows a transcript file like `tail -f` from a line whose offset the index found, handing
/// each line on as JSON a phone takes (`light::line`). Blocking: move it into `spawn_blocking`
/// for each read.
pub struct Tail {
    reader: BufReader<File>,
    next_line: u64,
    partial: Vec<u8>,
}

impl Tail {
    /// From `offset`, where line `line` starts.
    pub fn open_at(path: &Path, offset: u64, line: u64) -> Result<Self> {
        let mut file = File::open(path)?;
        file.seek(SeekFrom::Start(offset))?;
        Ok(Self { reader: BufReader::with_capacity(1024 * 1024, file), next_line: line, partial: Vec::new() })
    }

    pub fn next_line(&self) -> u64 {
        self.next_line
    }

    /// Up to `max` complete lines appended since the last call, with their line numbers.
    pub fn read_available(&mut self, max: u64) -> Result<Vec<(u64, Vec<u8>)>> {
        let mut out = Vec::new();
        while (out.len() as u64) < max {
            let n = self.reader.read_until(b'\n', &mut self.partial)?;
            if n == 0 || !self.partial.ends_with(b"\n") {
                // EOF, possibly mid-line: keep the partial line for the next call.
                // EOF is not sticky for files, so the next read sees appended data.
                return Ok(out);
            }
            let line = std::mem::take(&mut self.partial);
            out.push((self.next_line, light::line(&line).into_owned()));
            self.next_line += 1;
        }
        Ok(out)
    }
}

/// The working directory recorded in the session's first entries.
pub fn cwd_of(path: &Path) -> Result<PathBuf> {
    #[derive(serde::Deserialize)]
    struct Line {
        cwd: Option<String>,
    }
    let mut head = Vec::new();
    File::open(path)?.take(PEEK_BYTES).read_to_end(&mut head)?;
    head.split(|&b| b == b'\n')
        .filter_map(|line| serde_json::from_slice::<Line>(line).ok()?.cwd)
        .map(PathBuf::from)
        .next()
        .context("session has no working directory recorded")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    use std::io::Write;

    fn write_session(dir: &Path, project: &str, id: &str, lines: &[&str]) -> PathBuf {
        let p = dir.join(project);
        std::fs::create_dir_all(&p).unwrap();
        let path = p.join(format!("{id}.jsonl"));
        let mut f = std::fs::File::create(&path).unwrap();
        for l in lines {
            writeln!(f, "{l}").unwrap();
        }
        path
    }

    #[test]
    fn rejects_path_traversal_ids() {
        assert!(!is_valid_session_id("../etc/passwd"));
        assert!(!is_valid_session_id(""));
        assert!(is_valid_session_id("e17de74f-f327-4e98-a424-ff880bfbb35a"));
    }

    #[test]
    fn finds_session_files() {
        let dir = std::env::temp_dir().join(format!("ccr-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        write_session(&dir, "-Users-x-proj", "aaaa-1111", &[r#"{"type":"user","cwd":"/Users/x/proj"}"#]);
        assert_eq!(find_session_file(&dir, "aaaa-1111").unwrap().file_name().unwrap(), "aaaa-1111.jsonl");
        assert_eq!(cwd_of(&find_session_file(&dir, "aaaa-1111").unwrap()).unwrap(), PathBuf::from("/Users/x/proj"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn tail_follows_appends_and_partial_lines() {
        let dir = std::env::temp_dir().join(format!("ccr-tail-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = write_session(
            &dir,
            "p",
            "cccc",
            &[r#"{"type":"user","n":0}"#, r#"{"type":"user","n":1}"#, r#"{"type":"user","n":2}"#],
        );

        let index = crate::index::Index::default();
        let (offset, count) = index.locate(&path, 1).unwrap();
        assert_eq!(count, 3);
        let mut tail = Tail::open_at(&path, offset, 1).unwrap();
        let got = tail.read_available(100).unwrap();
        assert_eq!(got.iter().map(|(l, _)| *l).collect::<Vec<_>>(), vec![1, 2]);
        assert_eq!(got[0].1, br#"{"type":"user","n":1}"#);

        let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
        write!(f, r#"{{"type":"user","n":3"#).unwrap();
        f.flush().unwrap();
        assert!(tail.read_available(100).unwrap().is_empty(), "partial line is held back");
        writeln!(f, "}}").unwrap();
        let got = tail.read_available(100).unwrap();
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].0, 3);
        let entry: Value = serde_json::from_slice(&got[0].1).unwrap();
        assert_eq!(entry["n"], 3);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
