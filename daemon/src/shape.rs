//! What Claude's requests carry besides the conversation. Claude Code records the system prompt
//! and the tool definitions of its requests in the transcript, an `api-request-shape` entry at the
//! start and again whenever they change (a compaction, a server connected); their size is the part
//! of the context window the conversation doesn't fill. Any session has it, whether or not it is
//! open on the Mac with the mod, which measures the same with `/context`.

use serde::Deserialize;
use serde_json::Value;

/// How a shape entry starts in the transcript, as Claude Code writes it.
pub const LINE_START: &[u8] = br#"{"type":"api-request-shape""#;

/// Characters a token of the system prompt and the tools. On a session's first request the cache
/// read is exactly the prefix sessions share (the tools and the first two system blocks); over
/// 57 sessions that prefix came to 2.80–2.83 characters a token.
const CHARS_PER_TOKEN: f64 = 2.8;

/// The system prompt and the tool definitions, in tokens.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Base {
    pub system: u64,
    pub tools: u64,
}

#[derive(Deserialize)]
struct Line {
    shape: Shape,
}

#[derive(Deserialize)]
struct Shape {
    #[serde(default)]
    system: Vec<Block>,
    #[serde(default)]
    tools: Vec<Value>,
}

#[derive(Deserialize)]
struct Block {
    #[serde(default)]
    text: String,
}

/// The size of what a shape entry records; `None` for a line that is not one.
pub fn measure(line: &[u8]) -> Option<Base> {
    let line: Line = serde_json::from_slice(line).ok()?;
    let system: usize = line.shape.system.iter().map(|b| b.text.chars().count()).sum();
    // A tool loaded on demand is not in the window until Claude asks for it, and then it comes
    // with the conversation.
    let tools: usize = line
        .shape
        .tools
        .iter()
        .filter(|tool| tool.get("defer_loading").and_then(Value::as_bool) != Some(true))
        .map(|tool| serde_json::to_string(tool).map_or(0, |json| json.chars().count()))
        .sum();
    Some(Base { system: tokens(system), tools: tokens(tools) })
}

/// Whether a transcript line records a request's shape, which Claude Code begins with its type.
pub fn is_shape(line: &[u8]) -> bool {
    memchr::memmem::find(&line[..line.len().min(256)], br#""type":"api-request-shape""#).is_some()
}

fn tokens(chars: usize) -> u64 {
    (chars as f64 / CHARS_PER_TOKEN).round() as u64
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn counts_the_prompt_and_the_tools_given_up_front() {
        let line = serde_json::to_vec(&json!({
            "type": "api-request-shape",
            "shape": {
                "system": [{"type": "text", "text": "я".repeat(280)}, {"type": "text", "text": "a".repeat(2520)}],
                "tools": [
                    {"name": "Bash", "description": "x".repeat(2000)},
                    {"name": "WebSearch", "description": "y".repeat(9000), "defer_loading": true},
                ],
            },
        }))
        .unwrap();
        let base = measure(&line).unwrap();
        assert_eq!(base.system, 1000);
        let bash = serde_json::to_string(&json!({"name": "Bash", "description": "x".repeat(2000)})).unwrap();
        assert_eq!(base.tools, (bash.len() as f64 / CHARS_PER_TOKEN).round() as u64);
    }

    #[test]
    fn knows_its_line() {
        let line =
            format!(r#"{{"type":"api-request-shape","timestamp":"t","shape":{{"system":["{}"]}}}}"#, "x".repeat(9000));
        assert!(is_shape(line.as_bytes()));
        assert!(!is_shape(br#"{"type":"api-request","timestamp":"t"}"#));
        assert!(measure(br#"{"type":"user","message":{"content":"hi"}}"#).is_none());
    }
}
