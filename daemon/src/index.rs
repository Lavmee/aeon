//! What the daemon remembers about each transcript, so that it never reads one twice: the
//! session's summary for the list, where its lines start, for following it from any line, and
//! where Claude Code last recorded what its requests carry (`shape`).
//! Transcripts only grow, so both are brought up to date by reading what was appended since; a
//! file that got shorter or was replaced is read again.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use aeon_proto::{SessionInfo, truncate};
use anyhow::{Context, Result, bail};
use memchr::memmem;
use serde::Deserialize;

use crate::shape::{self, Base};

/// How much of a file's head a summary reads for where and how the session started.
const HEAD_BYTES: u64 = 512 * 1024;
/// How much of a file's tail a first summary reads for its latest title and prompt.
const TAIL_BYTES: u64 = 512 * 1024;
/// A line offset is kept every this many lines.
const CHECKPOINT: u64 = 1024;

#[derive(Default)]
pub struct Index {
    summaries: Mutex<HashMap<PathBuf, Summary>>,
    lines: Mutex<HashMap<PathBuf, Lines>>,
}

/// A transcript file as the list sees it.
#[derive(Clone)]
pub struct FileStat {
    pub path: PathBuf,
    pub modified: SystemTime,
    pub len: u64,
}

impl FileStat {
    pub fn modified_ms(&self) -> u64 {
        self.modified.duration_since(UNIX_EPOCH).unwrap_or(Duration::ZERO).as_millis() as u64
    }
}

#[derive(Clone, Default)]
struct Summary {
    modified: Option<SystemTime>,
    /// Bytes the summary has seen, up to the last complete line.
    seen: u64,
    cwd: Option<String>,
    git_branch: Option<String>,
    entrypoint: Option<String>,
    first_prompt: Option<String>,
    custom_title: Option<String>,
    last_prompt: Option<String>,
    /// How the last turn ended, when in an error: its kind.
    last_error: Option<String>,
}

#[derive(Default)]
struct Lines {
    /// Bytes counted, up to the last complete line.
    seen: u64,
    /// Complete lines in those bytes.
    count: u64,
    /// The offset of line `k * CHECKPOINT`, for every `k` so far.
    checkpoints: Vec<u64>,
    /// Where the last complete `api-request-shape` line starts.
    shape: Option<u64>,
    /// What the shape line at an offset measured, so that it is read once.
    measured: Option<(u64, Option<Base>)>,
}

impl Index {
    /// Every session's transcript under `projects_dir`, newest first. Blocking.
    pub fn files(projects_dir: &Path) -> Result<Vec<FileStat>> {
        let mut files = Vec::new();
        let projects = match std::fs::read_dir(projects_dir) {
            Ok(projects) => projects,
            // Claude Code hasn't kept a session here, or isn't installed: the agents with hosts of
            // their own still list theirs.
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(files),
            Err(e) => return Err(e).context("reading projects dir"),
        };
        for project in projects {
            let project = project?;
            if !project.file_type()?.is_dir() {
                continue;
            }
            let Ok(entries) = std::fs::read_dir(project.path()) else { continue };
            for entry in entries.flatten() {
                let path = entry.path();
                let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else { continue };
                if path.extension().is_some_and(|e| e == "jsonl") && crate::sessions::is_valid_session_id(stem) {
                    let Ok(meta) = entry.metadata() else { continue };
                    files.push(FileStat { path, modified: meta.modified()?, len: meta.len() });
                }
            }
        }
        files.sort_by_key(|f| std::cmp::Reverse(f.modified));
        // A session that moves into a worktree has its transcript copied to the worktree's project
        // folder, and Claude Code goes on in one copy: the newest is the session.
        let mut sessions = HashSet::new();
        files.retain(|f| sessions.insert(f.path.file_name().map(ToOwned::to_owned)));
        Ok(files)
    }

    /// The session's summary, from what is remembered and what was appended since. Blocking.
    /// `None` for a file with no conversation in it.
    pub fn summary(&self, file: &FileStat) -> Result<Option<SessionInfo>> {
        let cached = self.summaries.lock().unwrap().get(&file.path).cloned();
        let summary = match cached {
            // Read to the end and not touched since. The time alone isn't enough: on Linux it moves
            // in steps of milliseconds, and an append within one keeps it.
            Some(s) if s.modified == Some(file.modified) && s.seen == file.len => s,
            Some(s) if s.seen <= file.len => extend(&file.path, s, file)?,
            _ => summarize(&file.path, file)?,
        };
        let info = summary.info(&file.path, file);
        self.summaries.lock().unwrap().insert(file.path.clone(), summary);
        Ok(info)
    }

    /// Where line `line` starts, and how many complete lines the file has; past the end, the end.
    /// Blocking.
    pub fn locate(&self, path: &Path, line: u64) -> Result<(u64, u64)> {
        let mut all = self.lines.lock().unwrap();
        let lines = all.entry(path.to_path_buf()).or_default();
        let mut file = counted(path, lines)?;
        if line >= lines.count {
            return Ok((lines.seen, lines.count));
        }
        let k = (line / CHECKPOINT) as usize;
        let mut offset = lines.checkpoints[k];
        let mut at = k as u64 * CHECKPOINT;
        file.seek(SeekFrom::Start(offset))?;
        let mut buf = vec![0u8; 256 * 1024];
        while at < line {
            let n = file.read(&mut buf)?;
            if n == 0 {
                bail!("{} got shorter while it was read", path.display());
            }
            for i in memchr::memchr_iter(b'\n', &buf[..n]) {
                at += 1;
                if at == line {
                    return Ok((offset + i as u64 + 1, lines.count));
                }
            }
            offset += n as u64;
        }
        Ok((offset, lines.count))
    }

    /// What Claude's requests carry besides the conversation, as the transcript last recorded
    /// it; `None` before Claude Code first recorded it, and in transcripts from before it did.
    /// Blocking.
    pub fn base(&self, path: &Path) -> Result<Option<Base>> {
        let mut all = self.lines.lock().unwrap();
        let lines = all.entry(path.to_path_buf()).or_default();
        let mut file = counted(path, lines)?;
        let Some(offset) = lines.shape else { return Ok(None) };
        if let Some((at, base)) = lines.measured
            && at == offset
        {
            return Ok(base);
        }
        file.seek(SeekFrom::Start(offset))?;
        let mut line = Vec::new();
        BufReader::new(file).read_until(b'\n', &mut line)?;
        let base = shape::measure(&line);
        lines.measured = Some((offset, base));
        Ok(base)
    }

    /// Forgets files that are gone, so the maps don't keep what was deleted.
    pub fn retain(&self, alive: &[FileStat]) {
        let keep: std::collections::HashSet<&Path> = alive.iter().map(|f| f.path.as_path()).collect();
        self.summaries.lock().unwrap().retain(|p, _| keep.contains(p.as_path()));
        self.lines.lock().unwrap().retain(|p, _| keep.contains(p.as_path()));
    }
}

/// The file, its lines counted up to its end; counted again from the start if it got shorter.
fn counted(path: &Path, lines: &mut Lines) -> Result<File> {
    let mut file = File::open(path)?;
    let len = file.metadata()?.len();
    if len < lines.seen {
        *lines = Lines::default();
    }
    count_from(&mut file, lines, len)?;
    Ok(file)
}

/// Counts the lines appended since `lines.seen`, up to the last complete one, and notes the last
/// complete shape line among them.
fn count_from(file: &mut File, lines: &mut Lines, len: u64) -> Result<()> {
    if lines.checkpoints.is_empty() {
        lines.checkpoints.push(0);
    }
    if len <= lines.seen {
        return Ok(());
    }
    let mut buf = vec![0u8; 1024 * 1024];
    // Each read starts where the previous one's last line did, so that the start of a line is
    // never cut between two reads; only a line longer than a read is read on from its middle.
    let mut offset = lines.seen;
    let mut at_line_start = true;
    // A shape line counts once its end is there: Claude Code may be writing it.
    let mut shape_line = None;
    loop {
        file.seek(SeekFrom::Start(offset))?;
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        let chunk = &buf[..n];
        if at_line_start && chunk.starts_with(shape::LINE_START) {
            shape_line = Some(offset);
        }
        let mut last_newline = None;
        for i in memchr::memchr_iter(b'\n', chunk) {
            if let Some(start) = shape_line.take() {
                lines.shape = Some(start);
            }
            lines.count += 1;
            lines.seen = offset + i as u64 + 1;
            if lines.count.is_multiple_of(CHECKPOINT) {
                lines.checkpoints.push(lines.seen);
            }
            if chunk[i + 1..].starts_with(shape::LINE_START) {
                shape_line = Some(lines.seen);
            }
            last_newline = Some(i);
        }
        match last_newline {
            Some(i) => {
                offset += i as u64 + 1;
                at_line_start = true;
            }
            None => {
                offset += n as u64;
                at_line_start = false;
            }
        }
    }
    Ok(())
}

impl Summary {
    fn info(&self, path: &Path, file: &FileStat) -> Option<SessionInfo> {
        let title = self.custom_title.clone().or_else(|| self.first_prompt.as_deref().map(|p| truncate(p.trim(), 120)));
        if self.cwd.is_none() && title.is_none() {
            return None;
        }
        Some(SessionInfo {
            id: path.file_stem()?.to_str()?.to_string(),
            // A Claude Code transcript: the first agent's, which a session names by none.
            agent: None,
            project: path.parent()?.file_name()?.to_str()?.to_string(),
            cwd: self.cwd.clone(),
            title,
            last_prompt: self.last_prompt.clone(),
            git_branch: self.git_branch.clone(),
            entrypoint: self.entrypoint.clone(),
            updated_at_ms: file.modified_ms(),
            size_bytes: file.len,
            running: false,
            desktop: None,
            busy_since_ms: None,
            last_error: self.last_error.clone(),
            pinned: None,
            pinned_under: None,
            in_sidebar: false,
        })
    }
}

/// A first summary: the head for where the session started, the tail for its latest title.
fn summarize(path: &Path, file: &FileStat) -> Result<Summary> {
    let mut f = File::open(path)?;
    let mut summary = Summary { modified: Some(file.modified), ..Summary::default() };
    let mut head = Vec::new();
    (&mut f).take(HEAD_BYTES).read_to_end(&mut head)?;
    let head = &head[..complete_len(&head)];
    // Line by line until where and how it started are known; serde skips the heavy parts.
    let mut parsed = 0usize;
    for line in head.split_inclusive(|&b| b == b'\n') {
        parsed += line.len();
        let Ok(entry) = serde_json::from_slice::<Line>(line) else { continue };
        summary.cwd = summary.cwd.or(entry.cwd.clone());
        summary.entrypoint = summary.entrypoint.or(entry.entrypoint.clone());
        summary.git_branch = summary.git_branch.or(entry.git_branch.clone());
        if summary.first_prompt.is_none() {
            summary.first_prompt = entry.prompt();
        }
        summary.absorb(&entry);
        if summary.cwd.is_some() && summary.entrypoint.is_some() && summary.first_prompt.is_some() {
            break;
        }
    }
    // A short session may end in what was parsed: the tail below then has nothing to say.
    summary.note_last_turn(&head[..parsed]);
    // Titles and the last prompt in the rest: the latest win, and they are near the end.
    let start = (parsed as u64).max(file.len.saturating_sub(TAIL_BYTES));
    let mut chunk = Vec::new();
    f.seek(SeekFrom::Start(start))?;
    (&mut f).take(file.len.saturating_sub(start)).read_to_end(&mut chunk)?;
    // Past what was parsed, the chunk starts mid-line.
    let from =
        if start > parsed as u64 { chunk.iter().position(|&b| b == b'\n').map_or(chunk.len(), |i| i + 1) } else { 0 };
    let complete = from + complete_len(&chunk[from..]);
    summary.scan_appended(&chunk[from..complete]);
    summary.seen = start + complete as u64;
    Ok(summary)
}

/// A summary brought up to date with what was appended since it was made.
fn extend(path: &Path, mut summary: Summary, file: &FileStat) -> Result<Summary> {
    let mut f = File::open(path)?;
    f.seek(SeekFrom::Start(summary.seen))?;
    let mut chunk = Vec::new();
    (&mut f).take(file.len - summary.seen).read_to_end(&mut chunk)?;
    let complete = complete_len(&chunk);
    summary.scan_appended(&chunk[..complete]);
    summary.seen += complete as u64;
    summary.modified = Some(file.modified);
    // A session that had no prompt in its head yet (it was just started) may have one now.
    if summary.first_prompt.is_none() || summary.cwd.is_none() {
        for line in complete_lines(&chunk[..complete]) {
            let Ok(entry) = serde_json::from_slice::<Line>(line) else { continue };
            summary.cwd = summary.cwd.or(entry.cwd.clone());
            summary.entrypoint = summary.entrypoint.or(entry.entrypoint.clone());
            if summary.first_prompt.is_none() {
                summary.first_prompt = entry.prompt();
            }
        }
    }
    Ok(summary)
}

impl Summary {
    /// Titles, the last prompt, the branch and how the last turn ended from appended lines,
    /// parsing only the lines that carry them: the rest may be screenshots megabytes long.
    fn scan_appended(&mut self, bytes: &[u8]) {
        self.note_last_turn(bytes);
        for needle in [&b"\"custom-title\""[..], &b"\"last-prompt\""[..]] {
            for at in memmem::find_iter(bytes, needle) {
                let line = line_around(bytes, at);
                if let Ok(entry) = serde_json::from_slice::<Line>(line) {
                    self.absorb(&entry);
                }
            }
        }
        // The latest branch: the session may have switched.
        if let Some(at) = memmem::rfind(bytes, b"\"gitBranch\":\"") {
            let rest = &bytes[at + 13..];
            if let Some(end) = memchr::memchr(b'"', rest)
                && let Ok(branch) = std::str::from_utf8(&rest[..end])
                && !branch.is_empty()
            {
                self.git_branch = Some(branch.to_string());
            }
        }
    }

    /// How the last turn ended, from the last thing said in these lines. A turn that failed ends
    /// with an entry Claude Code wrote in Claude's place, `isApiErrorMessage` with the error's
    /// kind; anything said after it (your next message, Claude's answer) ends the failure. Lines
    /// where nothing is said leave it as it was. From the end back, so only the last few are read.
    fn note_last_turn(&mut self, bytes: &[u8]) {
        let mut end = bytes.len();
        while end > 0 {
            let start = memchr::memrchr(b'\n', &bytes[..end - 1]).map_or(0, |i| i + 1);
            let line = &bytes[start..end];
            end = start;
            if memmem::find(line, b"\"type\":\"user\"").is_none()
                && memmem::find(line, b"\"type\":\"assistant\"").is_none()
            {
                continue;
            }
            let Ok(said) = serde_json::from_slice::<Said>(line) else { continue };
            if said.is_sidechain || !matches!(said.kind.as_deref(), Some("user" | "assistant")) {
                continue;
            }
            self.last_error = said
                .is_api_error
                .then(|| said.error.as_ref().and_then(serde_json::Value::as_str).unwrap_or("error").to_string());
            return;
        }
    }

    fn absorb(&mut self, entry: &Line) {
        match entry.kind.as_deref() {
            Some("custom-title") => {
                if let Some(t) = &entry.custom_title {
                    self.custom_title = Some(t.clone());
                }
            }
            Some("last-prompt") => {
                if let Some(p) = &entry.last_prompt {
                    self.last_prompt = Some(truncate(p.trim(), 300));
                }
            }
            _ => {}
        }
    }
}

/// Whether a line says something in the conversation, and whether it is a failed turn's end.
#[derive(Deserialize)]
struct Said {
    #[serde(rename = "type")]
    kind: Option<String>,
    #[serde(rename = "isSidechain", default)]
    is_sidechain: bool,
    #[serde(rename = "isApiErrorMessage", default)]
    is_api_error: bool,
    error: Option<serde_json::Value>,
}

/// The fields a summary reads from a line; serde skips the rest without building it.
#[derive(Deserialize)]
struct Line {
    #[serde(rename = "type")]
    kind: Option<String>,
    cwd: Option<String>,
    #[serde(rename = "gitBranch")]
    git_branch: Option<String>,
    entrypoint: Option<String>,
    #[serde(rename = "isMeta")]
    is_meta: Option<bool>,
    message: Option<Message>,
    #[serde(rename = "customTitle")]
    custom_title: Option<String>,
    #[serde(rename = "lastPrompt")]
    last_prompt: Option<String>,
}

#[derive(Deserialize)]
pub(crate) struct Message {
    pub content: Option<Content>,
}

/// A message's content: a string, or blocks. Read straight from the line, not buffered first as
/// an untagged enum would: a line can be a screenshot megabytes long.
pub(crate) enum Content {
    Text(String),
    Blocks(Vec<Block>),
}

impl<'de> Deserialize<'de> for Content {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visitor;
        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = Content;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a string or a list of blocks")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Content, E> {
                Ok(Content::Text(v.to_string()))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(self, mut seq: A) -> Result<Content, A::Error> {
                let mut blocks = Vec::new();
                while let Some(block) = seq.next_element::<Block>()? {
                    blocks.push(block);
                }
                Ok(Content::Blocks(blocks))
            }
        }
        deserializer.deserialize_any(Visitor)
    }
}

#[derive(Deserialize)]
pub(crate) struct Block {
    #[serde(rename = "type")]
    pub kind: Option<String>,
    pub text: Option<String>,
}

impl Content {
    /// The text of it: the string, or its text blocks one under another.
    pub fn text(&self) -> String {
        match self {
            Content::Text(s) => s.clone(),
            Content::Blocks(blocks) => blocks
                .iter()
                .filter(|b| b.kind.as_deref() == Some("text"))
                .filter_map(|b| b.text.as_deref())
                .collect::<Vec<_>>()
                .join("\n"),
        }
    }
}

impl Line {
    /// The text a person typed, skipping tool results, meta entries and `<command-…>` wrappers.
    fn prompt(&self) -> Option<String> {
        if self.kind.as_deref() != Some("user") || self.is_meta == Some(true) {
            return None;
        }
        let text = self.message.as_ref()?.content.as_ref()?.text();
        let text = text.trim();
        (!text.is_empty() && !text.starts_with('<')).then(|| text.to_string())
    }
}

/// The lines of `buf` that end in a newline.
fn complete_lines(buf: &[u8]) -> impl Iterator<Item = &[u8]> {
    buf[..complete_len(buf)].split(|&b| b == b'\n').filter(|l| !l.is_empty())
}

/// The length of `buf` up to its last newline.
fn complete_len(buf: &[u8]) -> usize {
    memchr::memrchr(b'\n', buf).map_or(0, |i| i + 1)
}

/// The line `at` is in.
fn line_around(buf: &[u8], at: usize) -> &[u8] {
    let start = memchr::memrchr(b'\n', &buf[..at]).map_or(0, |i| i + 1);
    let end = memchr::memchr(b'\n', &buf[at..]).map_or(buf.len(), |i| at + i);
    &buf[start..end]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn stat(path: &Path) -> FileStat {
        let meta = std::fs::metadata(path).unwrap();
        FileStat { path: path.to_path_buf(), modified: meta.modified().unwrap(), len: meta.len() }
    }

    #[test]
    fn a_machine_without_claudes_sessions_lists_none() {
        let missing = std::env::temp_dir().join(format!("aeon-no-projects-{}", std::process::id()));
        assert!(Index::files(&missing).unwrap().is_empty(), "an agent with a host of its own still lists its own");
    }

    #[test]
    fn summaries_follow_appends() {
        let dir = std::env::temp_dir().join(format!("ccr-index-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("p")).unwrap();
        let path = dir.join("p/aaaa.jsonl");
        let mut f = std::fs::File::create(&path).unwrap();
        writeln!(f, r#"{{"type":"user","cwd":"/x","gitBranch":"main","entrypoint":"cli","message":{{"content":[{{"type":"text","text":"Fix it"}},{{"type":"image","source":{{"data":"AAAA"}}}}]}}}}"#).unwrap();
        let index = Index::default();
        let info = index.summary(&stat(&path)).unwrap().unwrap();
        assert_eq!(info.title.as_deref(), Some("Fix it"));
        assert_eq!(info.git_branch.as_deref(), Some("main"));

        writeln!(f, r#"{{"type":"assistant","gitBranch":"feature/x","message":{{"content":"ok"}}}}"#).unwrap();
        writeln!(f, r#"{{"type":"custom-title","customTitle":"Named"}}"#).unwrap();
        write!(f, r#"{{"type":"last-prompt","lastPrompt":"half"#).unwrap();
        f.flush().unwrap();
        let info = index.summary(&stat(&path)).unwrap().unwrap();
        assert_eq!(info.title.as_deref(), Some("Named"));
        assert_eq!(info.git_branch.as_deref(), Some("feature/x"));
        assert_eq!(info.last_prompt, None, "a partial line waits");
        writeln!(f, r#"" }}"#).unwrap();
        let info = index.summary(&stat(&path)).unwrap().unwrap();
        assert_eq!(info.last_prompt.as_deref(), Some("half"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn tells_a_turn_that_ended_in_an_error() {
        let dir = std::env::temp_dir().join(format!("ccr-failed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("p")).unwrap();
        let path = dir.join("p/bbbb.jsonl");
        let mut f = std::fs::File::create(&path).unwrap();
        writeln!(f, r#"{{"type":"user","cwd":"/x","entrypoint":"cli","message":{{"content":"Fix it"}}}}"#).unwrap();
        writeln!(f, r#"{{"type":"assistant","message":{{"content":[{{"type":"text","text":"On it"}}]}}}}"#).unwrap();
        let index = Index::default();
        assert_eq!(index.summary(&stat(&path)).unwrap().unwrap().last_error, None);

        // Retries, a subagent's failure and the hook summary after it don't end the turn.
        writeln!(
            f,
            r#"{{"type":"system","subtype":"api_error","level":"error","error":{{"message":"Connection error."}}}}"#
        )
        .unwrap();
        writeln!(f, r#"{{"isSidechain":false,"type":"assistant","isApiErrorMessage":true,"error":"rate_limit","message":{{"content":[{{"type":"text","text":"You've hit your session limit"}}]}}}}"#).unwrap();
        writeln!(f, r#"{{"type":"assistant","isSidechain":true,"isApiErrorMessage":true,"error":"server_error","message":{{"content":"lost"}}}}"#).unwrap();
        writeln!(f, r#"{{"type":"system","subtype":"stop_hook_summary"}}"#).unwrap();
        let info = index.summary(&stat(&path)).unwrap().unwrap();
        assert_eq!(info.last_error.as_deref(), Some("rate_limit"));

        writeln!(f, r#"{{"type":"user","message":{{"content":"Try again"}}}}"#).unwrap();
        assert_eq!(index.summary(&stat(&path)).unwrap().unwrap().last_error, None);
        // Read afresh, as after a restart of the daemon.
        writeln!(f, r#"{{"type":"assistant","isApiErrorMessage":true,"message":{{"content":"API Error"}}}}"#).unwrap();
        assert_eq!(Index::default().summary(&stat(&path)).unwrap().unwrap().last_error.as_deref(), Some("error"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn locates_lines_past_checkpoints() {
        let dir = std::env::temp_dir().join(format!("ccr-lines-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("l.jsonl");
        let mut f = std::fs::File::create(&path).unwrap();
        for n in 0..3000 {
            writeln!(f, r#"{{"n":{n}}}"#).unwrap();
        }
        f.flush().unwrap();
        let index = Index::default();
        let bytes = std::fs::read(&path).unwrap();
        for line in [0u64, 1, 1023, 1024, 2500, 2999] {
            let (offset, count) = index.locate(&path, line).unwrap();
            assert_eq!(count, 3000);
            let expected = format!("{{\"n\":{line}}}\n");
            assert!(bytes[offset as usize..].starts_with(expected.as_bytes()), "line {line}");
        }
        assert_eq!(index.locate(&path, 5000).unwrap(), (bytes.len() as u64, 3000));
        writeln!(f, r#"{{"n":3000}}"#).unwrap();
        assert_eq!(index.locate(&path, 3000).unwrap().1, 3001);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn finds_the_last_complete_shape() {
        let dir = std::env::temp_dir().join(format!("ccr-shape-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("s.jsonl");
        // A system prompt of `chars` characters: `chars / 2.8` tokens.
        let shape = |chars: usize| {
            format!(
                r#"{{"type":"api-request-shape","shape":{{"system":[{{"type":"text","text":"{}"}}],"tools":[]}}}}"#,
                "a".repeat(chars)
            )
        };
        let read = 1024 * 1024;
        let mut bytes = format!("{}\n", shape(280)).into_bytes();
        // The next shape line starts 10 bytes before the end of the first read.
        let filler = read - 10 - bytes.len();
        bytes.extend(format!("{{\"n\":\"{}\"}}\n", "x".repeat(filler - 9)).as_bytes());
        assert_eq!(bytes.len(), read - 10);
        bytes.extend(format!("{}\n", shape(560)).as_bytes());
        bytes.extend(format!("{{\"big\":\"{}\"}}\n", "y".repeat(read * 3 / 2)).as_bytes());
        bytes.extend(b"{\"n\":1}\n");
        std::fs::write(&path, &bytes).unwrap();
        let index = Index::default();
        assert_eq!(index.base(&path).unwrap().map(|b| b.system), Some(200));
        assert_eq!(index.locate(&path, u64::MAX).unwrap().1, 5);

        // Still being written: it counts once its line ends.
        let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
        write!(f, "{}", shape(840)).unwrap();
        assert_eq!(index.base(&path).unwrap().map(|b| b.system), Some(200));
        writeln!(f).unwrap();
        assert_eq!(index.base(&path).unwrap().map(|b| b.system), Some(300));
        // Longer than a read.
        writeln!(f, "{}", shape(read * 2)).unwrap();
        let long = (read as f64 * 2.0 / 2.8).round() as u64;
        assert_eq!(index.base(&path).unwrap().map(|b| b.system), Some(long));
        assert_eq!(index.locate(&path, u64::MAX).unwrap().1, 7);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
