//! What the daemon remembers about each transcript, so that it never reads one twice: the
//! session's summary for the list, and where its lines start, for following it from any line.
//! Transcripts only grow, so both are brought up to date by reading what was appended since; a
//! file that got shorter or was replaced is read again.

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail};
use cc_remote_proto::{SessionInfo, truncate};
use memchr::memmem;
use serde::Deserialize;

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
}

#[derive(Default)]
struct Lines {
    /// Bytes counted, up to the last complete line.
    seen: u64,
    /// Complete lines in those bytes.
    count: u64,
    /// The offset of line `k * CHECKPOINT`, for every `k` so far.
    checkpoints: Vec<u64>,
}

impl Index {
    /// Every transcript under `projects_dir`, newest first. Blocking.
    pub fn files(projects_dir: &Path) -> Result<Vec<FileStat>> {
        let mut files = Vec::new();
        for project in std::fs::read_dir(projects_dir).context("reading projects dir")? {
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
        Ok(files)
    }

    /// The session's summary, from what is remembered and what was appended since. Blocking.
    /// `None` for a file with no conversation in it.
    pub fn summary(&self, file: &FileStat) -> Result<Option<SessionInfo>> {
        let cached = self.summaries.lock().unwrap().get(&file.path).cloned();
        let summary = match cached {
            Some(s) if s.modified == Some(file.modified) && s.seen <= file.len => s,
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
        let mut file = File::open(path)?;
        let len = file.metadata()?.len();
        if len < lines.seen {
            *lines = Lines::default();
        }
        count_from(&mut file, lines, len)?;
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

    /// Forgets files that are gone, so the maps don't keep what was deleted.
    pub fn retain(&self, alive: &[FileStat]) {
        let keep: std::collections::HashSet<&Path> = alive.iter().map(|f| f.path.as_path()).collect();
        self.summaries.lock().unwrap().retain(|p, _| keep.contains(p.as_path()));
        self.lines.lock().unwrap().retain(|p, _| keep.contains(p.as_path()));
    }
}

/// Counts the lines appended since `lines.seen`, up to the last complete one.
fn count_from(file: &mut File, lines: &mut Lines, len: u64) -> Result<()> {
    if lines.checkpoints.is_empty() {
        lines.checkpoints.push(0);
    }
    if len <= lines.seen {
        return Ok(());
    }
    file.seek(SeekFrom::Start(lines.seen))?;
    let mut buf = vec![0u8; 1024 * 1024];
    let mut offset = lines.seen;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        for i in memchr::memchr_iter(b'\n', &buf[..n]) {
            lines.count += 1;
            lines.seen = offset + i as u64 + 1;
            if lines.count.is_multiple_of(CHECKPOINT) {
                lines.checkpoints.push(lines.seen);
            }
        }
        offset += n as u64;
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
    // Titles and the last prompt in the rest: the latest win, and they are near the end.
    let start = (parsed as u64).max(file.len.saturating_sub(TAIL_BYTES));
    let mut chunk = Vec::new();
    f.seek(SeekFrom::Start(start))?;
    (&mut f).take(file.len.saturating_sub(start)).read_to_end(&mut chunk)?;
    // Past what was parsed, the chunk starts mid-line.
    let from = if start > parsed as u64 { chunk.iter().position(|&b| b == b'\n').map_or(chunk.len(), |i| i + 1) } else { 0 };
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
    /// Titles, the last prompt and the branch from appended lines, parsing only the lines that
    /// carry them: the rest may be screenshots megabytes long.
    fn scan_appended(&mut self, bytes: &[u8]) {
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
struct Message {
    content: Option<Content>,
}

/// A message's content: a string, or blocks. Read straight from the line, not buffered first as
/// an untagged enum would: a line can be a screenshot megabytes long.
enum Content {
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
struct Block {
    #[serde(rename = "type")]
    kind: Option<String>,
    text: Option<String>,
}

impl Line {
    /// The text a person typed, skipping tool results, meta entries and `<command-…>` wrappers.
    fn prompt(&self) -> Option<String> {
        if self.kind.as_deref() != Some("user") || self.is_meta == Some(true) {
            return None;
        }
        let text = match self.message.as_ref()?.content.as_ref()? {
            Content::Text(s) => s.clone(),
            Content::Blocks(blocks) => blocks
                .iter()
                .filter(|b| b.kind.as_deref() == Some("text"))
                .filter_map(|b| b.text.as_deref())
                .collect::<Vec<_>>()
                .join("\n"),
        };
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
}
