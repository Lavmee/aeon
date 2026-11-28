//! How Claude's last turn in a transcript ended, for the push that says it is done: with the
//! desktop app's next-step box (`wrap_up`), with Claude's last words, or with the error that
//! stopped it. Read from the end of the file back to the message that started the turn.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use serde::Deserialize;
use serde_json::Value;

/// How much of a transcript's end is read: a turn's last records are there.
const TAIL_BYTES: u64 = 256 * 1024;
/// The desktop app's tool that ends a turn with a recap and, maybe, a question.
const WRAP_UP: &str = "mcp__ccd_turn__wrap_up";
/// What Claude Code records when someone stops a turn.
const INTERRUPTED: &str = "[Request interrupted";

#[derive(Debug, Clone, PartialEq)]
pub enum Ending {
    /// The desktop app's next-step box: what Claude did, and the decision it left, if any.
    NextStep { recap: String, ask: Option<String> },
    /// What Claude said last; empty when it said nothing.
    Said(String),
    /// Stopped by an error: its kind (`rate_limit`, `authentication_failed`, …) and Claude Code's words.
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

/// The fields read from a record; serde skips the rest without building it.
#[derive(Deserialize)]
struct Record {
    #[serde(rename = "type")]
    kind: Option<String>,
    #[serde(rename = "isSidechain", default)]
    is_sidechain: bool,
    #[serde(rename = "isMeta", default)]
    is_meta: bool,
    #[serde(rename = "isApiErrorMessage", default)]
    is_api_error: bool,
    error: Option<Value>,
    message: Option<Message>,
}

#[derive(Deserialize)]
struct Message {
    content: Option<Value>,
}

fn ending(bytes: &[u8]) -> Option<Ending> {
    let mut said: Option<String> = None;
    let mut claude_spoke = false;
    for line in bytes.split(|b| *b == b'\n').rev() {
        if line.is_empty() {
            continue;
        }
        let Ok(record) = serde_json::from_slice::<Record>(line) else { continue };
        if record.is_sidechain || record.is_meta {
            continue;
        }
        let blocks = blocks(record.message.and_then(|m| m.content));
        match record.kind.as_deref() {
            Some("assistant") => {
                if record.is_api_error && !claude_spoke {
                    let kind = record.error.as_ref().and_then(Value::as_str).unwrap_or("error").to_string();
                    return Some(Ending::Failed { kind, text: text_of(&blocks) });
                }
                claude_spoke = true;
                // A record is one block as a rule; the last of several counts first.
                for block in blocks.iter().rev() {
                    match block.get("type").and_then(Value::as_str) {
                        Some("tool_use") if block.get("name").and_then(Value::as_str) == Some(WRAP_UP) => {
                            if let Some(step) = block.get("input").and_then(next_step) {
                                return Some(step);
                            }
                        }
                        Some("text") if said.is_none() => {
                            let text = block.get("text").and_then(Value::as_str).unwrap_or_default().trim();
                            if !text.is_empty() {
                                said = Some(text.to_string());
                            }
                        }
                        _ => {}
                    }
                }
            }
            Some("user") => {
                if !claude_spoke && text_of(&blocks).starts_with(INTERRUPTED) {
                    return Some(Ending::Interrupted);
                }
                // A tool's result is part of the turn; anything else said to Claude started it.
                if blocks.iter().any(|b| b.get("type").and_then(Value::as_str) == Some("tool_result")) {
                    continue;
                }
                break;
            }
            _ => {}
        }
    }
    claude_spoke.then(|| Ending::Said(said.unwrap_or_default()))
}

/// A message's content as blocks: a plain string is one text block.
fn blocks(content: Option<Value>) -> Vec<Value> {
    match content {
        Some(Value::Array(blocks)) => blocks,
        Some(Value::String(text)) => vec![serde_json::json!({ "type": "text", "text": text })],
        _ => Vec::new(),
    }
}

/// The blocks' text, trimmed.
fn text_of(blocks: &[Value]) -> String {
    let parts: Vec<&str> = blocks
        .iter()
        .filter(|b| b.get("type").and_then(Value::as_str) == Some("text"))
        .filter_map(|b| b.get("text").and_then(Value::as_str))
        .collect();
    parts.join("\n").trim().to_string()
}

/// `{"recap": …, "ask": …, "actions": […]}`; none when it says nothing.
fn next_step(input: &Value) -> Option<Ending> {
    let field =
        |key: &str| input.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
    let (recap, ask) = (field("recap"), field("ask"));
    if recap.is_none() && ask.is_none() {
        return None;
    }
    Some(Ending::NextStep { recap: recap.unwrap_or_default(), ask })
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
    fn markdown_reads_as_plain_words() {
        assert_eq!(
            plain(
                "## Итог\n\n- **Исправил** краш в `PushNotifications.swift`\n- см. [README](README.md:12)\n```\ncode\n```"
            ),
            "Итог Исправил краш в PushNotifications.swift см. README"
        );
    }
}
