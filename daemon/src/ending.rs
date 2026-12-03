//! How the agent's last turn in a session ended, for the push that says it is done: with a
//! next-step box (the desktop app's `wrap_up`), with the agent's last words, or with the error that
//! stopped it. Read from the timeline's records of the session's end, back to the message that
//! started the turn: of the end of a transcript, or the records a host gives.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use aeon_proto::timeline::{Item, Notice, Record, ToolKind};

use crate::agents::claude;

/// How much of a transcript's end is read: a turn's last records are there.
const TAIL_BYTES: u64 = 256 * 1024;

#[derive(Debug, Clone, PartialEq)]
pub enum Ending {
    /// The next-step box: what the agent did, and the decision it left, if any.
    NextStep { recap: String, ask: Option<String> },
    /// What the agent said last; empty when it said nothing.
    Said(String),
    /// Stopped by an error: its kind (`rate_limit`, `authentication_failed`, …) and the agent's words.
    Failed { kind: String, text: String },
    /// Someone stopped it.
    Interrupted,
}

/// How the transcript's last turn ended; `None` when Claude said nothing in it, or the file
/// can't be read. Blocking.
pub fn last_turn(path: &Path) -> Option<Ending> {
    ending(&tail(path).ok()?)
}

/// The file's last complete lines.
fn tail(path: &Path) -> std::io::Result<Vec<u8>> {
    let mut file = File::open(path)?;
    let start = file.metadata()?.len().saturating_sub(TAIL_BYTES);
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    if start > 0 {
        // The first line is cut.
        let first = memchr::memchr(b'\n', &bytes).map_or(bytes.len(), |i| i + 1);
        bytes.drain(..first);
    }
    Ok(bytes)
}

fn ending(bytes: &[u8]) -> Option<Ending> {
    of_records(bytes.split(|b| *b == b'\n').filter(|line| !line.is_empty()).map(|line| claude::record(0, line)))
}

/// How the last turn of these records, the session's last ones in order, ended; `None` when the
/// agent said nothing in it.
pub fn of_records(records: impl DoubleEndedIterator<Item = Record>) -> Option<Ending> {
    let mut said: Option<String> = None;
    let mut spoke = false;
    for record in records.rev() {
        // The last of a record's items counts first.
        for item in record.items.into_iter().rev() {
            match item {
                Item::TurnError { kind, text } if !spoke => return Some(Ending::Failed { kind, text }),
                Item::Notice { notice: Notice::Interrupted } if !spoke => return Some(Ending::Interrupted),
                Item::Call { tool, .. } => {
                    spoke = true;
                    if let ToolKind::NextStep { recap, ask, .. } = tool.kind
                        && (!recap.is_empty() || ask.is_some())
                    {
                        return Some(Ending::NextStep { recap, ask });
                    }
                }
                Item::Text { text } => {
                    spoke = true;
                    said.get_or_insert(text);
                }
                Item::Thinking { .. } | Item::TurnError { .. } => spoke = true,
                // A tool's result is part of the turn, and a compaction happens within one. The
                // turn's end comes after what was said in it.
                Item::Result(_)
                | Item::Notice { notice: Notice::Compacted }
                | Item::TurnEnded { .. }
                | Item::Unknown => {}
                // Anything else said to the agent started the turn.
                Item::User { .. } | Item::Notice { .. } | Item::TaskEnded { .. } => {
                    return spoke.then(|| Ending::Said(said.unwrap_or_default()));
                }
            }
        }
    }
    spoke.then(|| Ending::Said(said.unwrap_or_default()))
}

/// Markdown as one paragraph of plain words: no headings' hashes, list marks, emphasis, code
/// ticks, code blocks or links' addresses.
pub fn plain(markdown: &str) -> String {
    let mut out = String::new();
    let mut in_code = false;
    for line in markdown.lines() {
        let line = line.trim();
        if line.starts_with("```") {
            in_code = !in_code;
            continue;
        }
        let line = line.trim_start_matches('#').trim_start();
        let line = line
            .strip_prefix("- ")
            .or_else(|| line.strip_prefix("* "))
            .or_else(|| line.strip_prefix("> "))
            .unwrap_or(line);
        if in_code || line.is_empty() {
            continue;
        }
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(&unlink(&line.replace("**", "").replace('`', "")));
    }
    out
}

/// `[words](address)` → `words`.
fn unlink(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(open) = rest.find('[') {
        let after = &rest[open + 1..];
        let Some(close) = after.find("](") else { break };
        let Some(end) = after[close + 2..].find(')') else { break };
        out.push_str(&rest[..open]);
        out.push_str(&after[..close]);
        rest = &after[close + 2 + end + 1..];
    }
    out.push_str(rest);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(records: &[&str]) -> Vec<u8> {
        let mut bytes = records.join("\n").into_bytes();
        bytes.push(b'\n');
        bytes
    }

    const PROMPT: &str = r#"{"type":"user","message":{"role":"user","content":"Почини пуши"}}"#;
    const TOOL_USE: &str = r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}"#;
    const TOOL_RESULT: &str =
        r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#;

    #[test]
    fn a_turn_with_the_next_step_box_ends_with_its_question() {
        let wrap_up = r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"mcp__ccd_turn__wrap_up","input":{"recap":" Fixed the crash. ","ask":"Commit?","actions":[{"label":"Yes"}]}}]}}"#;
        let result =
            r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"Shown"}]}}"#;
        let closing = r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Исправил."}]}}"#;
        let bytes = lines(&[PROMPT, TOOL_USE, TOOL_RESULT, wrap_up, result, closing]);
        assert_eq!(
            ending(&bytes),
            Some(Ending::NextStep { recap: "Fixed the crash.".into(), ask: Some("Commit?".into()) })
        );
    }

    #[test]
    fn otherwise_with_what_claude_said_last() {
        let first = r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Смотрю."}]}}"#;
        let last = r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Готово, тесты прошли."}]}}"#;
        let side = r#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"агент"}]}}"#;
        let blob =
            r#"{"type":"api-request-blob","message":{"role":"assistant","content":[{"type":"text","text":"нет"}]}}"#;
        let bytes = lines(&[PROMPT, first, TOOL_USE, TOOL_RESULT, last, side, blob]);
        assert_eq!(ending(&bytes), Some(Ending::Said("Готово, тесты прошли.".into())));
        // A wrap_up of the turn before doesn't count.
        let old = r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t0","name":"mcp__ccd_turn__wrap_up","input":{"recap":"old"}}]}}"#;
        assert_eq!(ending(&lines(&[old, PROMPT, last])), Some(Ending::Said("Готово, тесты прошли.".into())));
        // Tools alone, no words.
        assert_eq!(ending(&lines(&[PROMPT, TOOL_USE, TOOL_RESULT])), Some(Ending::Said(String::new())));
        // Nothing from Claude yet.
        assert_eq!(ending(&lines(&[PROMPT])), None);
    }

    #[test]
    fn a_failed_or_stopped_turn_says_so() {
        let limit = r#"{"type":"assistant","isApiErrorMessage":true,"error":"rate_limit","message":{"content":[{"type":"text","text":"You've hit your session limit"}]}}"#;
        assert_eq!(
            ending(&lines(&[PROMPT, TOOL_USE, TOOL_RESULT, limit])),
            Some(Ending::Failed { kind: "rate_limit".into(), text: "You've hit your session limit".into() })
        );
        let stopped = r#"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#;
        assert_eq!(ending(&lines(&[PROMPT, TOOL_USE, stopped])), Some(Ending::Interrupted));
    }

    #[test]
    fn another_agents_turn_ends_with_what_it_said_before_its_end() {
        let record = |line, items| Record { line, items, ..Record::default() };
        let records = vec![
            record(1, vec![Item::User { text: "Fix the build".into(), pictures: Vec::new() }]),
            record(2, vec![Item::Text { text: "Fixed.".into() }]),
            record(3, vec![Item::TurnEnded { duration_ms: 372_000 }]),
        ];
        assert_eq!(of_records(records.into_iter()), Some(Ending::Said("Fixed.".into())));
    }

    #[test]
    fn markdown_reads_as_plain_words() {
        assert_eq!(
            plain(
                "## Итог\n\n- **Исправил** краш в `PushNotifications.swift`\n- см. [README](README.md:12)\n```\ncode\n```"
            ),
            "Итог Исправил краш в PushNotifications.swift см. README"
        );
    }
}
