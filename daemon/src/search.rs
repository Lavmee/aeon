//! Search across the transcripts (`Request::Search`): sessions by their name, last prompt, folder
//! or branch, and messages by what the person and Claude wrote, the newest sessions first, within
//! a time budget. A line is parsed only when its raw bytes hold the words: most never are.

use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use aeon_proto::{MessageHit, SessionInfo};
use anyhow::{Result, bail};
use regex::{Regex, RegexBuilder};
use serde::Deserialize;

use crate::index::{Content, FileStat, Index, Message};

/// The longest a search looks before it says there is more.
pub const BUDGET: Duration = Duration::from_secs(3);
/// Messages a search finds before it stops, unless asked for fewer.
pub const LIMIT: usize = 50;
/// The most a search may be asked for.
pub const MAX_LIMIT: usize = 200;
/// Messages found in one session, when the search goes through all of them: the rest of a long
/// session would crowd out the others.
const PER_SESSION: usize = 5;
/// Characters of a snippet on each side of the match.
const AROUND: usize = 70;

/// What is looked for, as words in what was said and as bytes in a raw line.
pub struct Query {
    words: Regex,
    raw: regex::bytes::Regex,
}

impl Query {
    pub fn new(text: &str) -> Result<Self> {
        let text = text.trim();
        if text.chars().count() < 2 {
            bail!("type at least two characters to search");
        }
        let words = RegexBuilder::new(&regex::escape(text)).case_insensitive(true).build()?;
        // In the line the words are in JSON: a quote or a backslash in them is escaped there.
        let json = serde_json::to_string(text)?;
        let raw =
            regex::bytes::RegexBuilder::new(&regex::escape(&json[1..json.len() - 1])).case_insensitive(true).build()?;
        Ok(Self { words, raw })
    }

    /// A match in a hosted agent's message, in the same units as a transcript match.
    pub fn snippet(&self, text: &str) -> Option<(String, Vec<[u32; 2]>)> {
        Some(snippet(text, self.words.find(text)?.range(), &self.words))
    }

    /// Whether the session's name, last prompt, folder or branch has the words.
    pub fn names(&self, info: &SessionInfo) -> bool {
        let folder = info.cwd.as_deref().and_then(|c| Path::new(c).file_name()).map(|n| n.to_string_lossy());
        [info.title.as_deref(), info.last_prompt.as_deref(), folder.as_deref(), info.git_branch.as_deref()]
            .into_iter()
            .flatten()
            .any(|text| self.words.is_match(text))
    }
}

/// How far a search goes.
pub struct Bounds {
    pub limit: usize,
    /// Every message of a session, when only that one is searched.
    pub per_session: usize,
    pub until: Instant,
}

impl Bounds {
    pub fn new(limit: Option<usize>, one_session: bool) -> Self {
        Self {
            limit: limit.unwrap_or(LIMIT).clamp(1, MAX_LIMIT),
            per_session: if one_session { usize::MAX } else { PER_SESSION },
            until: Instant::now() + BUDGET,
        }
    }
}

/// How a search ended: whether sessions are left, and the time to go on before.
pub struct End {
    pub more: bool,
    pub before_ms: Option<u64>,
}

/// Goes through `files`, newest first, and gives `found` each session that matches with its
/// messages that do; `found` says whether to go on. Stops at the limit, at the time, when `stop`
/// is set or `found` says no. Blocking.
pub fn walk(
    index: &Index,
    files: &[FileStat],
    query: &Query,
    bounds: &Bounds,
    stop: &AtomicBool,
    mut found: impl FnMut(SessionInfo, Vec<MessageHit>) -> bool,
) -> End {
    let mut messages = 0;
    for (at, file) in files.iter().enumerate() {
        let left = |at: usize| End {
            more: at < files.len(),
            before_ms: files.get(at.wrapping_sub(1)).map(FileStat::modified_ms),
        };
        if stop.load(Ordering::Relaxed) || Instant::now() >= bounds.until || messages >= bounds.limit {
            return left(at);
        }
        let info = match index.summary(file) {
            Ok(Some(info)) => info,
            Ok(None) => continue,
            Err(e) => {
                tracing::debug!(path = %file.path.display(), "not searched: {e:#}");
                continue;
            }
        };
        let cap = bounds.per_session.min(bounds.limit - messages);
        let hits = match scan(&file.path, &info.id, query, cap, bounds.until, stop) {
            Ok(hits) => hits,
            Err(e) => {
                tracing::debug!(path = %file.path.display(), "not searched: {e:#}");
                Vec::new()
            }
        };
        if hits.is_empty() && !query.names(&info) {
            continue;
        }
        messages += hits.len();
        if !found(info, hits) {
            return left(at + 1);
        }
    }
    End { more: false, before_ms: None }
}

/// The messages of a transcript with the words, at most `cap`, in the order they were written.
/// Only complete lines count, numbered as `Subscribe` numbers them.
fn scan(
    path: &Path,
    session: &str,
    query: &Query,
    cap: usize,
    until: Instant,
    stop: &AtomicBool,
) -> Result<Vec<MessageHit>> {
    let mut reader = BufReader::with_capacity(1024 * 1024, File::open(path)?);
    let mut hits = Vec::new();
    let mut line = Vec::new();
    let mut number = 0u64;
    loop {
        line.clear();
        if reader.read_until(b'\n', &mut line)? == 0 || line.last() != Some(&b'\n') {
            break;
        }
        if query.raw.is_match(&line)
            && let Some((role, text, timestamp)) = said(&line)
            && let Some(at) = query.words.find(&text)
        {
            let (snippet, ranges) = snippet(&text, at.range(), &query.words);
            hits.push(MessageHit { session_id: session.to_string(), line: number, role, snippet, ranges, timestamp });
            if hits.len() >= cap {
                break;
            }
        }
        number += 1;
        if number.is_multiple_of(256) && (stop.load(Ordering::Relaxed) || Instant::now() >= until) {
            break;
        }
    }
    Ok(hits)
}

/// The fields of a line that say who wrote what.
#[derive(Deserialize)]
struct Said {
    #[serde(rename = "type")]
    kind: Option<String>,
    #[serde(rename = "isMeta", default)]
    is_meta: bool,
    #[serde(rename = "isSidechain", default)]
    is_sidechain: bool,
    /// `auto_continuation` is a turn the desktop app started by itself, written as a person's line.
    #[serde(rename = "turnOrigin")]
    turn_origin: Option<String>,
    message: Option<Message>,
    attachment: Option<Queued>,
    timestamp: Option<String>,
}

/// A message sent during a turn, which the transcript keeps as an attachment.
#[derive(Deserialize)]
struct Queued {
    #[serde(rename = "type")]
    kind: Option<String>,
    prompt: Option<Content>,
}

/// What the person or Claude wrote in the line, and who: a person's message, a message sent
/// during a turn, or Claude's text. Not tools' input or output, thinking, a subagent's words, or
/// the wrappers of slash commands and their output.
fn said(line: &[u8]) -> Option<(String, String, Option<String>)> {
    let said: Said = serde_json::from_slice(line).ok()?;
    if said.is_sidechain || said.is_meta || said.turn_origin.as_deref() == Some("auto_continuation") {
        return None;
    }
    let (role, text) = match said.kind.as_deref()? {
        "user" => ("user", said.message?.content?.text()),
        "assistant" => ("assistant", said.message?.content?.text()),
        "attachment" => {
            let queued = said.attachment?;
            (queued.kind.as_deref() == Some("queued_command")).then_some(())?;
            ("user", queued.prompt?.text())
        }
        _ => return None,
    };
    let text = text.trim();
    if text.is_empty() || (role == "user" && text.starts_with('<')) {
        return None;
    }
    Some((role.to_string(), text.to_string(), said.timestamp))
}

/// The words around `hit` on one line, with `…` where they are cut, and where the query is in
/// them in UTF-16 code units.
fn snippet(text: &str, hit: std::ops::Range<usize>, words: &Regex) -> (String, Vec<[u32; 2]>) {
    let before: Vec<(usize, char)> = text[..hit.start].char_indices().collect();
    let start = before.len().checked_sub(AROUND).map_or(0, |at| before[at].0);
    let end = text[hit.end..].char_indices().nth(AROUND).map_or(text.len(), |(at, _)| hit.end + at);
    let mut out = String::new();
    if start > 0 {
        out.push('…');
    }
    out.push_str(&text[start..end].split_whitespace().collect::<Vec<_>>().join(" "));
    if end < text.len() {
        out.push('…');
    }
    let ranges = words
        .find_iter(&out)
        .map(|m| {
            let from = out[..m.start()].encode_utf16().count() as u32;
            [from, from + m.as_str().encode_utf16().count() as u32]
        })
        .collect();
    (out, ranges)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// A transcript removed when the test ends.
    struct Kept(std::path::PathBuf);

    impl Drop for Kept {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    fn transcript(lines: &[serde_json::Value], tail: &str) -> Kept {
        let path = std::env::temp_dir().join(format!("aeon-search-{}.jsonl", crate::server::new_uuid().unwrap()));
        let mut file = File::create(&path).unwrap();
        for line in lines {
            writeln!(file, "{line}").unwrap();
        }
        write!(file, "{tail}").unwrap();
        Kept(path)
    }

    fn user(text: &str) -> serde_json::Value {
        serde_json::json!({"type": "user", "message": {"role": "user", "content": text}, "timestamp": "t"})
    }

    fn found(path: &Path, query: &str) -> Vec<(u64, String, String)> {
        let far = Instant::now() + Duration::from_secs(60);
        scan(path, "s", &Query::new(query).unwrap(), usize::MAX, far, &AtomicBool::new(false))
            .unwrap()
            .into_iter()
            .map(|hit| (hit.line, hit.role, hit.snippet))
            .collect()
    }

    #[test]
    fn finds_what_was_said_and_nothing_else() {
        let file = transcript(
            &[
                user("Почему на CI падает сборка?"),
                serde_json::json!({"type": "assistant", "message": {"content": [
                    {"type": "thinking", "thinking": "сборка думает"},
                    {"type": "text", "text": "Сборка падает на линковке."},
                    {"type": "tool_use", "name": "Bash", "input": {"command": "echo сборка"}}]}}),
                serde_json::json!({"type": "user", "message": {"content": [
                    {"type": "tool_result", "content": "сборка succeeded"}]}}),
                serde_json::json!({"type": "user", "isMeta": true, "message": {"content": "сборка meta"}}),
                serde_json::json!({"type": "user", "isSidechain": true, "message": {"content": "сборка agent"}}),
                serde_json::json!({"type": "user", "turnOrigin": "auto_continuation", "message": {"content": "сборка"}}),
                user("<command-name>/сборка</command-name>"),
                serde_json::json!({"type": "attachment", "attachment": {"type": "queued_command", "prompt": "и сборку тоже"}}),
                serde_json::json!({"type": "user", "message": {"content": [
                    {"type": "image", "source": {"data": "c2JvcmthCg=="}}, {"type": "text", "text": "посмотри"}]}}),
            ],
            // Claude Code is writing this one: not a line yet.
            r#"{"type":"user","message":{"content":"сборка half"#,
        );
        let hits = found(&file.0, "сборк");
        let lines: Vec<(u64, &str)> = hits.iter().map(|(line, role, _)| (*line, role.as_str())).collect();
        // Cyrillic matches without case, in the person's words, Claude's text and a queued message.
        assert_eq!(lines, [(0, "user"), (1, "assistant"), (7, "user")]);
        assert!(found(&file.0, "c2JvcmthCg").is_empty(), "a picture's bytes aren't words");
        assert!(found(&file.0, "role").is_empty(), "nor the line's keys");
    }

    #[test]
    fn quotes_and_backslashes_match_as_written() {
        let file = transcript(&[user(r#"run "cargo test" in C:\work"#)], "");
        assert_eq!(found(&file.0, r#""cargo test""#).len(), 1);
        assert_eq!(found(&file.0, r"C:\work").len(), 1);
    }

    #[test]
    fn a_snippet_is_cut_around_the_hit_and_measured_in_utf16() {
        let words = RegexBuilder::new("needle").case_insensitive(true).build().unwrap();
        let text = format!("{}😀 the\n\nNeedle  here{}", "a".repeat(100), "b".repeat(100));
        let at = words.find(&text).unwrap().range();
        let (snippet, ranges) = snippet(&text, at, &words);
        assert!(snippet.starts_with('…') && snippet.ends_with('…'));
        assert!(snippet.contains("😀 the Needle here"), "whitespace collapsed: {snippet}");
        let [from, to] = ranges[0];
        let utf16: Vec<u16> = snippet.encode_utf16().collect();
        assert_eq!(String::from_utf16(&utf16[from as usize..to as usize]).unwrap(), "Needle");
    }

    #[test]
    fn a_session_is_capped_and_a_search_stops_when_told() {
        let lines: Vec<_> = (0..20).map(|n| user(&format!("needle {n}"))).collect();
        let file = transcript(&lines, "");
        let meta = std::fs::metadata(&file.0).unwrap();
        let files = [FileStat { path: file.0.clone(), modified: meta.modified().unwrap(), len: meta.len() }];
        let (index, query) = (Index::default(), Query::new("needle").unwrap());

        let mut given = Vec::new();
        let end = walk(&index, &files, &query, &Bounds::new(None, false), &AtomicBool::new(false), |_, hits| {
            given.push(hits.len());
            true
        });
        assert_eq!(given, [PER_SESSION], "a long session doesn't crowd out the others");
        assert!(!end.more);
        // Searched alone, all of it.
        let mut given = Vec::new();
        walk(&index, &files, &query, &Bounds::new(None, true), &AtomicBool::new(false), |_, hits| {
            given.push(hits.len());
            true
        });
        assert_eq!(given, [20]);

        let end = walk(&index, &files, &query, &Bounds::new(None, false), &AtomicBool::new(true), |_, _| {
            panic!("the client is gone: nothing more is looked at")
        });
        assert!(end.more && end.before_ms.is_none(), "it stopped before the first");
        assert!(Query::new(" a ").is_err(), "too short");
    }
}
