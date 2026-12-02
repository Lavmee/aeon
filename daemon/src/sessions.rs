//! Reads Claude Code session transcripts from `~/.claude/projects/<project>/<id>.jsonl`.
//! Desktop-app sessions, CLI sessions and SDK sessions all land there.

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use anyhow::{Context, Result, bail};

use aeon_proto::Response;

use crate::agents::claude;
use crate::{light, shape};

/// How much of a file's head is read for its working directory.
const PEEK_BYTES: u64 = 512 * 1024;

pub fn is_valid_session_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

/// The session's transcript. A session that moved into a worktree has a copy in each project
/// folder it was in, and only the newest goes on.
pub fn find_session_file(projects_dir: &Path, session_id: &str) -> Result<PathBuf> {
    if !is_valid_session_id(session_id) {
        bail!("invalid session id");
    }
    let file_name = format!("{session_id}.jsonl");
    let mut newest: Option<(SystemTime, PathBuf)> = None;
    for project in std::fs::read_dir(projects_dir).context("reading projects dir")? {
        let candidate = project?.path().join(&file_name);
        let Ok(meta) = std::fs::metadata(&candidate) else { continue };
        let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
        if meta.is_file() && newest.as_ref().is_none_or(|(time, _)| modified > *time) {
            newest = Some((modified, candidate));
        }
    }
    newest.map(|(_, path)| path).with_context(|| format!("session {session_id} not found"))
}

/// How a client takes transcript lines: as they are (`Response::Entry`, lightened by `light`), or
/// as the timeline has them (`Response::Record`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Form {
    Entry,
    Record,
}

/// Lines read from a transcript, as frames for a client.
#[derive(Debug, Default)]
pub struct Batch {
    /// The frames, each ending with a line break, to send as they are.
    pub frames: Vec<u8>,
    /// How many lines they are.
    pub lines: u64,
    /// One of them recorded what Claude's requests carry besides the conversation (`shape`).
    pub shape: bool,
}

/// Follows a transcript file like `tail -f` from a line whose offset the index found, handing
/// each line on as a frame a client takes. Blocking: move it into `spawn_blocking` for each read.
pub struct Tail {
    reader: BufReader<File>,
    next_line: u64,
    partial: Vec<u8>,
    form: Form,
}

impl Tail {
    /// From `offset`, where line `line` starts.
    pub fn open_at(path: &Path, offset: u64, line: u64, form: Form) -> Result<Self> {
        let mut file = File::open(path)?;
        file.seek(SeekFrom::Start(offset))?;
        Ok(Self { reader: BufReader::with_capacity(1024 * 1024, file), next_line: line, partial: Vec::new(), form })
    }

    pub fn next_line(&self) -> u64 {
        self.next_line
    }

    /// Up to `max` complete lines appended since the last call.
    pub fn read_available(&mut self, max: u64) -> Result<Batch> {
        let mut batch = Batch::default();
        while batch.lines < max {
            let n = self.reader.read_until(b'\n', &mut self.partial)?;
            if n == 0 || !self.partial.ends_with(b"\n") {
                // EOF, possibly mid-line: keep the partial line for the next call.
                // EOF is not sticky for files, so the next read sees appended data.
                return Ok(batch);
            }
            let line = std::mem::take(&mut self.partial);
            batch.shape |= shape::is_shape(&line);
            match self.form {
                Form::Entry => {
                    let entry = light::line(&line);
                    batch.frames.extend_from_slice(
                        format!(r#"{{"type":"entry","line":{},"entry":"#, self.next_line).as_bytes(),
                    );
                    batch.frames.extend_from_slice(&entry);
                    batch.frames.extend_from_slice(b"}\n");
                }
                Form::Record => {
                    let record = Response::Record(claude::record(self.next_line, &line));
                    serde_json::to_writer(&mut batch.frames, &record)?;
                    batch.frames.push(b'\n');
                }
            }
            batch.lines += 1;
            self.next_line += 1;
        }
        Ok(batch)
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
    fn a_session_copied_into_a_worktree_is_its_newest_copy() {
        let dir = std::env::temp_dir().join(format!("ccr-moved-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let line = r#"{"type":"user","message":{"content":"hi"}}"#;
        let main = write_session(&dir, "-x-proj", "bbbb", &[line]);
        let worktree = write_session(&dir, "-x-proj--worktrees-w", "bbbb", &[line]);
        write_session(&dir, "-x-proj", "cccc", &[line]);
        let touch = |path: &Path, secs: u64| {
            let time = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(secs);
            File::options().write(true).open(path).unwrap().set_modified(time).unwrap();
        };
        let listed =
            || -> Vec<PathBuf> { crate::index::Index::files(&dir).unwrap().into_iter().map(|f| f.path).collect() };
        // Either way round, whichever order the folders are read in.
        for (newer, older) in [(&main, &worktree), (&worktree, &main)] {
            touch(older, 1_000);
            touch(newer, 2_000);
            assert_eq!(&find_session_file(&dir, "bbbb").unwrap(), newer);
            let listed = listed();
            assert_eq!(listed.len(), 2, "one row for each session: {listed:?}");
            assert!(listed.contains(newer));
        }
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
        let mut tail = Tail::open_at(&path, offset, 1, Form::Entry).unwrap();
        let frames = |batch: Batch| -> Vec<Value> {
            batch
                .frames
                .split(|b| *b == b'\n')
                .filter(|f| !f.is_empty())
                .map(|f| serde_json::from_slice(f).unwrap())
                .collect()
        };
        let got = frames(tail.read_available(100).unwrap());
        assert_eq!(got.iter().map(|f| f["line"].as_u64().unwrap()).collect::<Vec<_>>(), vec![1, 2]);
        assert_eq!(got[0]["entry"], serde_json::json!({"type": "user", "n": 1}));

        let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
        write!(f, r#"{{"type":"user","n":3"#).unwrap();
        f.flush().unwrap();
        assert_eq!(tail.read_available(100).unwrap().lines, 0, "partial line is held back");
        writeln!(f, "}}").unwrap();
        let got = frames(tail.read_available(100).unwrap());
        assert_eq!(got.len(), 1);
        assert_eq!(got[0]["line"], 3);
        assert_eq!(got[0]["entry"]["n"], 3);

        // The same lines as the timeline has them: one record each, empty when nothing is drawn.
        let (offset, _) = index.locate(&path, 0).unwrap();
        let mut tail = Tail::open_at(&path, offset, 0, Form::Record).unwrap();
        let got = frames(tail.read_available(100).unwrap());
        assert_eq!(got, (0..4).map(|line| serde_json::json!({"type": "record", "line": line})).collect::<Vec<_>>());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
