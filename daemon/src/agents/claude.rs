//! Claude Code's transcripts as the timeline has them. One transcript line is one [`Record`]:
//! what was said, the tools Claude called and what they gave back, and the lines Claude Code puts
//! in a turn that nobody typed (a background task's end, a command's output, another session's
//! message) as notices. Its bookkeeping (meta messages, system reminders, a subagent's own lines,
//! the summary a compaction leaves for Claude) has nothing to draw.
//!
//! A line too big to go whole is read as `light` gives it to a phone that takes lines: its texts
//! cut and its pictures without their bytes, so both phones show the same. A record's pictures
//! never carry their bytes: a client asks for them by their number (`images`). The files Claude
//! gave the person (`SendUserFile`) come with the call's result, the pictures among them as
//! pictures of its line.

use std::borrow::Cow;
use std::sync::LazyLock;

use aeon_proto::timeline::{
    Answer, CallResult, Compaction, Hunk, Item, Meta, Notice, Picture, PlanItem, PlanStatus, Question, QuestionOption,
    Record, Subject, TaskAction, TaskStatus, TaskTarget, TextEdit, Tool, ToolKind,
};
use regex::Regex;
use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{Map, Value};

mod decision;
pub mod events;
mod info;
pub use decision::{ask, verdict};
pub use info::{ID, info};

/// What Claude Code records when someone stops a turn.
const INTERRUPTED: &str = "[Request interrupted";
/// Wrappers Claude Code adds around user turns that nobody typed.
const HIDDEN_PREFIXES: [&str; 6] =
    ["<system-reminder", "<command-", "<local-command-", "<user-memory-input", "<bash-", "Caveat: The messages below"];
/// The input fields that name a call, the first one a call has.
const NAMING_KEYS: [&str; 11] = [
    "command",
    "file_path",
    "notebook_path",
    "path",
    "pattern",
    "url",
    "query",
    "description",
    "prompt",
    "skill",
    "subagent_type",
];
/// Short fields that name a call none of `NAMING_KEYS` names.
const NAME_KEYS: [&str; 4] = ["title", "name", "action", "id"];
/// The desktop app's tools: its interface, not steps of Claude's work.
const DESKTOP_APP: &str = "mcp__ccd_turn__";

/// The fields of a line the timeline reads, the large ones kept as they are in the line until
/// one is needed.
#[derive(Deserialize)]
struct Line<'a> {
    #[serde(rename = "type")]
    kind: Option<Cow<'a, str>>,
    subtype: Option<Cow<'a, str>>,
    #[serde(rename = "isSidechain")]
    sidechain: Option<Value>,
    #[serde(rename = "isMeta")]
    meta: Option<Value>,
    #[serde(rename = "isCompactSummary")]
    compact_summary: Option<Value>,
    #[serde(rename = "isApiErrorMessage")]
    api_error: Option<Value>,
    /// An error's kind, with `isApiErrorMessage`.
    error: Option<Value>,
    cwd: Option<Value>,
    #[serde(rename = "gitBranch")]
    branch: Option<Value>,
    timestamp: Option<Value>,
    origin: Option<Value>,
    /// What started the turn a person's line begins.
    #[serde(rename = "turnOrigin")]
    turn_origin: Option<Cow<'a, str>>,
    #[serde(borrow)]
    message: Option<&'a RawValue>,
    #[serde(borrow)]
    attachment: Option<&'a RawValue>,
    #[serde(rename = "compactMetadata", borrow)]
    compact: Option<&'a RawValue>,
    /// What Claude Code adds about the line's one tool result: an edit's hunks, the answers to
    /// questions. Often the whole file around an edit, so read only when the line has one result.
    #[serde(rename = "toolUseResult", borrow)]
    result: Option<&'a RawValue>,
}

/// Of a tool result's `toolUseResult`, what the timeline reads.
#[derive(Deserialize, Default)]
struct ResultExtra {
    #[serde(rename = "structuredPatch")]
    patch: Option<Value>,
    answers: Option<Map<String, Value>>,
    /// The files the call gave the person, as `images::given_files` reads them.
    attachments: Option<Value>,
}

/// The record of transcript line `line`: empty for a line with nothing to draw, or not JSON.
pub fn record(line: u64, raw: &[u8]) -> Record {
    let raw = raw.strip_suffix(b"\n").unwrap_or(raw);
    let light = if raw.len() > crate::light::LIGHT_ENOUGH { crate::light::line(raw) } else { Cow::Borrowed(raw) };
    let raw = &*light;
    let mut record = Record { line, ..Record::default() };
    let Ok(head) = serde_json::from_slice::<Line>(raw) else { return record };
    let kind = head.kind.as_deref().unwrap_or_default();
    let sidechain = is_true(&head.sidechain);
    let drawn = matches!(kind, "user" | "assistant" | "system");
    let message: Option<Value> = match kind {
        "user" | "assistant" => head.message.and_then(|m| serde_json::from_str(m.get()).ok()),
        _ => None,
    };
    if drawn {
        record.meta = meta(&head, kind, message.as_ref(), sidechain);
    }
    // A turn the desktop app starts by itself (after it was quit during a turn, once a usage limit
    // resets, on a CI event) it writes as a person's message, which nobody said.
    let hidden = sidechain
        || is_true(&head.meta)
        || is_true(&head.compact_summary)
        || head.turn_origin.as_deref() == Some("auto_continuation");
    record.items = match kind {
        _ if !drawn && kind != "attachment" => Vec::new(),
        // A message sent while Claude worked keeps only whether a subagent sent it.
        "attachment" if !sidechain => head
            .attachment
            .and_then(|a| serde_json::from_str::<Value>(a.get()).ok())
            .filter(|a| a.get("type").and_then(Value::as_str) == Some("queued_command"))
            .map(|a| queued_items(&a))
            .unwrap_or_default(),
        _ if hidden => Vec::new(),
        "user" => {
            let content = message.as_ref().and_then(|m| m.get("content"));
            match head.origin.as_ref().and_then(|o| o.get("kind")).and_then(Value::as_str) {
                Some("task-notification") => task_items(&text_of(content)),
                Some("peer") => vec![report(head.origin.as_ref())],
                _ => user_items(content, head.result),
            }
        }
        "assistant" if is_true(&head.api_error) => vec![turn_error(head.error.as_ref(), message.as_ref())],
        "assistant" => assistant_items(message.as_ref()),
        "system" if head.subtype.as_deref() == Some("compact_boundary") => {
            vec![Item::Notice { notice: Notice::Compacted }]
        }
        _ => Vec::new(),
    };
    if !record.items.is_empty() {
        record.time = head.timestamp.as_ref().and_then(Value::as_str).map(str::to_string);
    }
    record
}

/// What the line tells beside the chat: where Claude works, and how full its context is.
fn meta(head: &Line, kind: &str, message: Option<&Value>, sidechain: bool) -> Meta {
    let text = |v: &Option<Value>| v.as_ref().and_then(Value::as_str).map(str::to_string);
    let mut meta = Meta { cwd: text(&head.cwd), branch: text(&head.branch), ..Meta::default() };
    if sidechain {
        return meta;
    }
    match kind {
        // What an answer was given: the uncached, cache-written and cache-read input together. An
        // error, or a reply Claude Code wrote itself, was given nothing.
        "assistant" => {
            let usage = message.and_then(|m| m.get("usage"));
            let tokens: f64 = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                .iter()
                .filter_map(|key| usage?.get(*key)?.as_f64())
                .sum();
            if tokens > 0.0 {
                meta.context_tokens = Some(tokens as u64);
            }
        }
        "system" if head.subtype.as_deref() == Some("compact_boundary") => {
            let before = head
                .compact
                .and_then(|c| serde_json::from_str::<Value>(c.get()).ok())
                .and_then(|c| c.get("preTokens")?.as_f64());
            meta.compacted = Some(Compaction { pre_tokens: before.map(|t| t as u64) });
        }
        _ => {}
    }
    meta
}

fn is_true(value: &Option<Value>) -> bool {
    matches!(value, Some(Value::Bool(true)))
}

/// What a person's turn holds: their words and pictures first, then the tools' results, and what
/// Claude Code put there itself as notices.
fn user_items(content: Option<&Value>, result: Option<&RawValue>) -> Vec<Item> {
    match content {
        Some(Value::String(text)) => text_items(text).unwrap_or_else(|| {
            visible_text(text).map(|text| vec![Item::User { text, pictures: Vec::new() }]).unwrap_or_default()
        }),
        Some(Value::Array(blocks)) => {
            let results = blocks.iter().filter(|b| block_type(b) == Some("tool_result")).count();
            let extra = (results == 1)
                .then(|| result.and_then(|r| serde_json::from_str::<ResultExtra>(r.get()).ok()))
                .flatten()
                .unwrap_or_default();
            let hunks = extra.patch.as_ref().and_then(hunks);
            let mut items = Vec::new();
            let mut texts = Vec::new();
            // Numbered as `images` finds them: the blocks in order, a result's own where it is.
            let mut next_picture = 0;
            let mut pictures = Vec::new();
            for block in blocks {
                match block_type(block) {
                    Some("text") => {
                        let Some(text) = block.get("text").and_then(Value::as_str) else { continue };
                        match text_items(text) {
                            Some(found) => items.extend(found),
                            None => texts.extend(visible_text(text)),
                        }
                    }
                    Some("image") => {
                        pictures.push(picture(block, next_picture));
                        next_picture += 1;
                    }
                    Some("tool_result") => {
                        let own: Vec<&Value> = block
                            .get("content")
                            .and_then(Value::as_array)
                            .map(|c| c.iter().filter(|b| block_type(b) == Some("image")).collect())
                            .unwrap_or_default();
                        let result_pictures =
                            own.iter().enumerate().map(|(i, b)| picture(b, next_picture + i as u32)).collect();
                        next_picture += own.len() as u32;
                        let Some(id) = block.get("tool_use_id").and_then(Value::as_str) else { continue };
                        let output = text_of(block.get("content"));
                        let answers = extra.answers.as_ref().map(given_answers).or_else(|| said_answers(&output));
                        items.push(Item::Result(CallResult {
                            call: id.to_string(),
                            error: block.get("is_error").and_then(Value::as_bool) == Some(true),
                            background: output.starts_with("Async agent launched")
                                || output.starts_with("Command running in background"),
                            output,
                            hunks: hunks.clone(),
                            pictures: result_pictures,
                            files: Vec::new(),
                            answers,
                        }));
                    }
                    _ => {}
                }
            }
            // What the line's call gave the person: the pictures numbered after the blocks' own,
            // as `images` finds them, the other files by path.
            if let Some(Item::Result(result)) = items.iter_mut().find(|item| matches!(item, Item::Result(_))) {
                for file in crate::images::given_files(extra.attachments.as_ref()) {
                    if file.picture {
                        result.pictures.push(Picture {
                            index: next_picture,
                            width: file.size.map(|s| s.0),
                            height: file.size.map(|s| s.1),
                            path: Some(file.path.to_string()),
                        });
                        next_picture += 1;
                    } else {
                        result.files.push(file.path.to_string());
                    }
                }
            }
            if !texts.is_empty() || !pictures.is_empty() {
                items.insert(0, Item::User { text: texts.join("\n\n"), pictures });
            }
            items
        }
        _ => Vec::new(),
    }
}

/// The items of a text Claude Code put in a person's turn: a stop, a task's end, a command's
/// output. None for a text someone may have written.
fn text_items(text: &str) -> Option<Vec<Item>> {
    if text.starts_with(INTERRUPTED) {
        return Some(vec![Item::Notice { notice: Notice::Interrupted }]);
    }
    // Older transcripts don't say where a turn came from.
    if text.trim().starts_with("<task-notification") {
        return Some(task_items(text));
    }
    let trimmed = text.trim();
    if trimmed.starts_with("<local-command-stdout>") || trimmed.starts_with("<local-command-stderr>") {
        return Some(
            command_output(text)
                .map(|text| Item::Notice { notice: Notice::CommandOutput { text } })
                .into_iter()
                .collect(),
        );
    }
    None
}

fn block_type(block: &Value) -> Option<&str> {
    block.get("type").and_then(Value::as_str)
}

/// A picture block's place, with its size from its header when its bytes are there.
fn picture(block: &Value, index: u32) -> Picture {
    let source = block.get("source");
    let given = |key: &str| source.and_then(|s| s.get(key)).and_then(Value::as_u64).map(|n| n as u32);
    // `light` keeps the size of a picture whose bytes it took out.
    let size = given("width")
        .zip(given("height"))
        .or_else(|| source.and_then(|s| s.get("data")).and_then(Value::as_str).and_then(crate::images::dimensions));
    Picture { index, width: size.map(|s| s.0), height: size.map(|s| s.1), path: None }
}

/// The reply Claude Code writes for a turn an error cut short (a limit, sign-in, the API).
fn turn_error(kind: Option<&Value>, message: Option<&Value>) -> Item {
    Item::TurnError {
        kind: kind.and_then(Value::as_str).unwrap_or("error").to_string(),
        text: text_of(message.and_then(|m| m.get("content"))).trim().to_string(),
    }
}

fn assistant_items(message: Option<&Value>) -> Vec<Item> {
    let Some(message) = message else { return Vec::new() };
    let content = message.get("content");
    // The reply Claude Code writes itself for a turn that was stopped, as it takes the next
    // message: nobody said it. Its other replies of its own (an API's error, a limit reached) tell
    // why a turn ended and stay.
    if message.get("model").and_then(Value::as_str) == Some("<synthetic>")
        && text_of(content) == "No response requested."
    {
        return Vec::new();
    }
    let Some(blocks) = content.and_then(Value::as_array) else {
        return content
            .and_then(Value::as_str)
            .map(|text| vec![Item::Text { text: text.to_string() }])
            .unwrap_or_default();
    };
    blocks
        .iter()
        .filter_map(|block| match block_type(block)? {
            "text" => {
                let text = block.get("text")?.as_str()?.trim();
                (!text.is_empty()).then(|| Item::Text { text: text.to_string() })
            }
            "tool_use" => {
                let id = block.get("id")?.as_str()?;
                let name = block.get("name")?.as_str()?;
                Some(Item::Call { id: id.to_string(), tool: tool(name, block.get("input").unwrap_or(&Value::Null)) })
            }
            "thinking" => Some(Item::Thinking {
                text: block.get("thinking").and_then(Value::as_str).unwrap_or_default().trim().to_string(),
            }),
            "redacted_thinking" => Some(Item::Thinking { text: String::new() }),
            _ => None,
        })
        .collect()
}

/// What reached Claude while it worked, joined to the turn rather than a turn of its own: a
/// person's message, a background task's end, another session's message.
fn queued_items(queued: &Value) -> Vec<Item> {
    let prompt = queued.get("prompt");
    let mode = queued.get("commandMode").and_then(Value::as_str);
    let origin = queued.get("origin");
    let from = origin.and_then(|o| o.get("kind")).and_then(Value::as_str);
    if mode == Some("task-notification") || from == Some("task-notification") {
        return task_items(&text_of(prompt));
    }
    if from == Some("peer") {
        return vec![report(origin)];
    }
    // `bash` and other modes are commands of the Mac's own, not words to Claude.
    if mode.unwrap_or("prompt") != "prompt" {
        return Vec::new();
    }
    user_items(prompt, None)
}

/// Another agent's report, or another session's message.
fn report(origin: Option<&Value>) -> Item {
    let from = origin.and_then(|o| o.get("name")).and_then(Value::as_str).map(str::to_string);
    Item::Notice { notice: Notice::Report { from } }
}

/// Text a person typed; none for wrappers such as `<system-reminder>`. A slash command reads as
/// it was typed. What was pasted reads without the `<pasted_content>` marks around it.
fn visible_text(text: &str) -> Option<String> {
    static PASTED: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"</?pasted_content[^>]*>").unwrap());
    let trimmed = text.trim();
    if trimmed.starts_with("<command-")
        && let Some(command) = command_line(trimmed)
    {
        return Some(command);
    }
    if trimmed.is_empty() || HIDDEN_PREFIXES.iter().any(|p| trimmed.starts_with(p)) {
        return None;
    }
    if !trimmed.contains("<pasted_content") {
        return Some(trimmed.to_string());
    }
    let unwrapped = PASTED.replace_all(trimmed, "");
    let unwrapped = unwrapped.trim();
    (!unwrapped.is_empty()).then(|| unwrapped.to_string())
}

/// A slash command as it was typed, `/review 12`, from what Claude Code records of it.
fn command_line(text: &str) -> Option<String> {
    let name = tag("command-name", text).filter(|n| !n.is_empty())?;
    let line = if name.starts_with('/') { name.to_string() } else { format!("/{name}") };
    match tag("command-args", text) {
        Some(args) if !args.is_empty() => Some(format!("{line} {args}")),
        _ => Some(line),
    }
}

/// What a command of Claude Code's own printed, without the terminal's colors and code marks. None
/// when it is empty, or for a compaction, which has a notice of its own.
fn command_output(text: &str) -> Option<String> {
    static COLORS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\x1B\[[0-9;]*[A-Za-z]").unwrap());
    let output = tag("local-command-stdout", text).or_else(|| tag("local-command-stderr", text)).unwrap_or_default();
    let plain = COLORS.replace_all(output, "").replace('`', "");
    let plain = plain.trim();
    (!plain.is_empty() && !plain.starts_with("Compacted")).then(|| plain.to_string())
}

/// A background task's end: its notice, and the end of the task the call started.
fn task_items(text: &str) -> Vec<Item> {
    static EXIT_CODE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"exit code (\d+)").unwrap());
    // `Background command "Wait for the build" completed (exit code 0)`: what is quoted is its name.
    let summary = tag("summary", text).unwrap_or_default();
    // An agent that stopped with background work of its own still running notifies each time that
    // work reports, as `completed`, a score of times at once: nothing ended, and it notifies again
    // when it does.
    let waits = summary.ends_with("is waiting on its own background work")
        || tag("note", text).is_some_and(|note| note.starts_with("This agent stopped with background work of its own"));
    if waits {
        return Vec::new();
    }
    let parts: Vec<&str> = summary.split('"').collect();
    let name = (parts.len() >= 3).then(|| parts[1].to_string());
    let status = match tag("status", text).map(str::to_lowercase).as_deref() {
        Some("failed" | "error") => TaskStatus::Failed,
        Some("killed" | "stopped" | "cancelled" | "canceled") => TaskStatus::Stopped,
        _ => TaskStatus::Finished,
    };
    let mut items = vec![Item::Notice { notice: Notice::Task { name, status } }];
    if let Some(call) = tag("tool-use-id", text) {
        let exit_code = EXIT_CODE.captures(summary).and_then(|c| c[1].parse().ok());
        items.push(Item::TaskEnded { call: call.to_string(), status, exit_code });
    }
    items
}

/// What `<name>…</name>` holds, trimmed.
fn tag<'a>(name: &str, text: &'a str) -> Option<&'a str> {
    let open = format!("<{name}>");
    let start = text.find(&open)? + open.len();
    let end = text[start..].find(&format!("</{name}>"))?;
    Some(text[start..start + end].trim())
}

/// The text of a message's content, whether it is one string or text blocks.
fn text_of(content: Option<&Value>) -> String {
    match content {
        Some(Value::String(text)) => text.clone(),
        Some(Value::Array(blocks)) => blocks
            .iter()
            .filter(|b| block_type(b) == Some("text"))
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

/// An edit's hunks from its result's `structuredPatch`; `[]` for a file the edit made.
fn hunks(patch: &Value) -> Option<Vec<Hunk>> {
    let number = |item: &Value, key: &str| item.get(key).and_then(Value::as_f64).map(|n| n.max(0.0) as u64);
    let hunks = patch.as_array()?.iter().filter_map(|item| {
        let old_start = number(item, "oldStart")?;
        let new_start = number(item, "newStart")?;
        let lines: Vec<String> =
            item.get("lines")?.as_array()?.iter().filter_map(Value::as_str).map(str::to_string).collect();
        // Counted from the lines when the patch doesn't say: a `\` line is about the line before.
        let count = |mark: char| lines.iter().filter(|l| !l.starts_with(mark) && !l.starts_with('\\')).count() as u64;
        Some(Hunk {
            old_start,
            old_count: number(item, "oldLines").unwrap_or_else(|| count('+')),
            new_start,
            new_count: number(item, "newLines").unwrap_or_else(|| count('-')),
            lines,
        })
    });
    Some(hunks.collect())
}

/// The answers Claude Code recorded with a question's result, by question; the options picked of
/// one joined by commas, as its result tells Claude.
fn given_answers(answers: &Map<String, Value>) -> Vec<Answer> {
    let text = |answer: &Value| match answer {
        Value::Array(picked) => Some(picked.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(",")),
        other => other.as_str().map(str::to_string),
    };
    answers
        .iter()
        .map(|(question, answer)| Answer { question: question.clone(), answer: answer_text(text(answer).as_deref()) })
        .collect()
}

/// The answers a question's result says in its text, `…: "question"="answer", "question"="answer".`:
/// what the mod gives Claude when the person answered on a phone. Each answer ends at the quote
/// that a separator, the text's end or the preview of the option picked (`" selected preview:`)
/// follows.
fn said_answers(output: &str) -> Option<Vec<Answer>> {
    const SAYS: &str = "\"=\"";
    let first = output.find(SAYS)?;
    let open = output[..first].find('"')?;
    if !output[..open].trim_end().ends_with(':') {
        return None;
    }
    let mut answers = Vec::new();
    let (mut question_start, mut says) = (open + 1, first);
    loop {
        let start = says + SAYS.len();
        let rest = &output[start..];
        let end = ["\", \"", "\". ", "\"\n", "\" selected preview:"]
            .iter()
            .filter_map(|separator| rest.find(separator))
            .min()
            .unwrap_or(rest.strip_suffix('"').map_or(rest.len(), str::len));
        answers.push(Answer {
            question: output[question_start..says].to_string(),
            answer: answer_text(Some(&rest[..end])),
        });
        // The next question starts after the last separator before its own `"="`, which follows
        // an answer's closing quote or the preview after it.
        let Some(next) = rest.find(SAYS) else { break };
        let Some(separator) = rest[..next].rfind(", \"") else { break };
        question_start = start + separator + 3;
        says = start + next;
    }
    Some(answers)
}

fn answer_text(answer: Option<&str>) -> Option<String> {
    answer.filter(|a| !a.is_empty() && *a != "[No preference]").map(str::to_string)
}

/// A tool call as the timeline tells of it.
pub fn tool(name: &str, input: &Value) -> Tool {
    let text = |key: &str| input.get(key).and_then(Value::as_str);
    let owned = |key: &str| text(key).map(str::to_string);
    // The transcript may keep it as text: `"run_in_background": "true"`.
    let background =
        matches!(input.get("run_in_background"), Some(Value::Bool(true))) || text("run_in_background") == Some("true");
    let edit = |item: &Value| TextEdit {
        old: item.get("old_string").and_then(Value::as_str).unwrap_or_default().to_string(),
        new: item.get("new_string").and_then(Value::as_str).unwrap_or_default().to_string(),
    };
    let task = |action, target| ToolKind::TaskControl { action, target };
    let kind = match name {
        "Bash" => ToolKind::Command {
            command: owned("command").unwrap_or_default(),
            description: owned("description"),
            background,
        },
        "BashOutput" => task(TaskAction::Output, TaskTarget::Command),
        "KillShell" => task(TaskAction::Stop, TaskTarget::Command),
        "TaskOutput" => task(TaskAction::Output, TaskTarget::Task),
        "TaskStop" => task(TaskAction::Stop, TaskTarget::Task),
        "Read" | "NotebookRead" => ToolKind::Read,
        "Edit" => ToolKind::Edit { edits: Some(vec![edit(input)]) },
        "MultiEdit" => ToolKind::Edit {
            edits: Some(
                input.get("edits").and_then(Value::as_array).map(|e| e.iter().map(edit).collect()).unwrap_or_default(),
            ),
        },
        "NotebookEdit" => ToolKind::Edit { edits: None },
        "Write" => ToolKind::Write { content: owned("content").unwrap_or_default() },
        "Grep" | "Glob" => ToolKind::Search,
        "WebFetch" => ToolKind::Fetch,
        "WebSearch" => ToolKind::WebSearch,
        "Task" | "Agent" => {
            ToolKind::Agent { agent: owned("subagent_type"), description: owned("description"), background }
        }
        "TodoWrite" => ToolKind::Todo { items: plan_items(input.get("todos"), Some("activeForm")) },
        "AskUserQuestion" => ToolKind::Question { questions: questions(input) },
        "ExitPlanMode" => ToolKind::Plan { plan: owned("plan").unwrap_or_default() },
        "SendUserFile" => {
            ToolKind::Files { caption: owned("caption").filter(|c| !c.trim().is_empty()), paths: sent(input) }
        }
        "mcp__ccd_turn__update_plan" => progress(input),
        "mcp__ccd_turn__wrap_up" => next_step(input),
        _ if name.starts_with(DESKTOP_APP) || name == "ToolSearch" => ToolKind::Internal,
        "Artifact" => ToolKind::Artifact,
        "Skill" => ToolKind::Skill,
        "SendMessage" => ToolKind::Message,
        _ => ToolKind::Other,
    };
    let holds_all = match &kind {
        ToolKind::Edit { edits } => edits.is_some(),
        ToolKind::Command { .. }
        | ToolKind::Write { .. }
        | ToolKind::Todo { .. }
        | ToolKind::Question { .. }
        | ToolKind::Plan { .. }
        | ToolKind::Progress { .. }
        | ToolKind::NextStep { .. }
        | ToolKind::Internal => true,
        _ => false,
    };
    let args = match input {
        Value::Object(fields) if !holds_all => fields.iter().map(|(k, v)| (k.clone(), v.clone())).collect(),
        _ => Map::new(),
    };
    Tool { name: display_name(name), subject: subject(name, input), kind, args }
}

/// What one line about a call names it by: a command's first line, the file a call works on, its
/// pattern, page or query, or a short field that names it.
fn subject(name: &str, input: &Value) -> Option<Subject> {
    let text = |key: &str| input.get(key).and_then(Value::as_str);
    let some = |words: &str| (!words.is_empty()).then(|| Subject::Text(words.to_string()));
    match name {
        "Bash" if text("command").is_some() => return some(without_cd(first_line(text("command")?))),
        // Its words say what it did; the id of the task says nothing.
        "TaskStop" | "TaskOutput" | "KillShell" | "BashOutput" => return None,
        "Artifact" => {
            let file = text("file_path").map(|p| p.rsplit('/').next().unwrap_or(p));
            return some(text("path").or(text("title")).or(file)?);
        }
        // An agent is named by its type and what it was sent to do, which the kind has.
        "Task" | "Agent" => return None,
        // What Claude says of the files; without words, the file when it is one.
        "SendUserFile" => {
            if let Some(caption) = text("caption").map(str::trim).filter(|c| !c.is_empty()) {
                return some(first_line(caption));
            }
            return match sent(input).as_slice() {
                [file] => Some(Subject::Path(file.clone())),
                _ => None,
            };
        }
        _ => {}
    }
    for key in NAMING_KEYS {
        if let Some(value) = text(key).filter(|v| !v.is_empty()) {
            let line = first_line(value).to_string();
            return Some(if key.ends_with("path") { Subject::Path(line) } else { Subject::Text(line) });
        }
    }
    // A to-do list is named by how many items it has, which the kind has.
    if name == "TodoWrite" && input.get("todos").is_some_and(Value::is_array) {
        return None;
    }
    NAME_KEYS
        .iter()
        .filter_map(|key| text(key))
        .find(|value| !value.is_empty() && !value.contains('\n'))
        .map(|value| Subject::Text(value.chars().take(120).collect()))
}

/// The first line of a text, as a line about a call shows it: one that starts with a line break
/// shows what follows it.
fn first_line(text: &str) -> &str {
    match text.split_once('\n') {
        None => text,
        Some(("", rest)) if !rest.is_empty() => rest,
        Some(("", _)) => text,
        Some((head, _)) => head,
    }
}

/// `swift build` of `cd /Users/me/app && swift build`: the folder it goes to says little.
fn without_cd(command: &str) -> &str {
    static CD: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"^\s*cd\s+("[^"]*"|'[^']*'|\S+)\s*(&&|;)\s*"#).unwrap());
    let Some(found) = CD.find(command) else { return command };
    let rest = &command[found.end()..];
    if rest.is_empty() { command } else { without_cd(rest) }
}

/// `mcp__github__create_issue` → `github · create_issue`; other names stay as they are.
fn display_name(name: &str) -> String {
    let Some(rest) = name.strip_prefix("mcp__") else { return name.to_string() };
    match rest.split_once("__") {
        Some((server, tool)) => format!("{server} · {tool}"),
        None => rest.to_string(),
    }
}

/// The items of a to-do or task list: their words, how one reads while under way (from
/// `active_key`), and their status.
fn plan_items(list: Option<&Value>, active_key: Option<&str>) -> Vec<PlanItem> {
    let Some(list) = list.and_then(Value::as_array) else { return Vec::new() };
    list.iter()
        .filter_map(|item| {
            let text = item.get("content")?.as_str()?;
            Some(PlanItem {
                text: text.to_string(),
                active_text: active_key.and_then(|key| item.get(key)?.as_str()).map(str::to_string),
                status: match item.get("status").and_then(Value::as_str) {
                    Some("completed") => PlanStatus::Done,
                    Some("in_progress") => PlanStatus::InProgress,
                    _ => PlanStatus::Pending,
                },
            })
        })
        .collect()
}

fn questions(input: &Value) -> Vec<Question> {
    let Some(list) = input.get("questions").and_then(Value::as_array) else { return Vec::new() };
    list.iter()
        .filter_map(|item| {
            let options = item.get("options").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
            Some(Question {
                question: item.get("question")?.as_str()?.to_string(),
                header: item.get("header").and_then(Value::as_str).map(str::to_string),
                options: options
                    .iter()
                    .filter_map(|option| {
                        Some(QuestionOption {
                            label: option.get("label")?.as_str()?.to_string(),
                            description: option.get("description").and_then(Value::as_str).map(str::to_string),
                        })
                    })
                    .collect(),
                multi_select: item.get("multiSelect").and_then(Value::as_bool) == Some(true),
            })
        })
        .collect()
}

/// The files a `SendUserFile` call names: a path each, or, for one passed on from elsewhere, its
/// name.
fn sent(input: &Value) -> Vec<String> {
    let files = input.get("files").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    files
        .iter()
        .filter_map(|file| file.as_str().or_else(|| file.get("file_name")?.as_str()))
        .map(str::to_string)
        .collect()
}

/// The desktop app's task list after a call of its tool.
fn progress(input: &Value) -> ToolKind {
    // Numbers from 1; what isn't one is no item.
    let number = |value: &Value| value.as_f64().filter(|n| *n >= 1.0).map(|n| n as u32);
    ToolKind::Progress {
        items: input.get("items").filter(|i| i.is_array()).map(|items| plan_items(Some(items), None)),
        advance: input.get("advance").and_then(Value::as_bool) == Some(true),
        done: input
            .get("done")
            .and_then(Value::as_array)
            .map(|d| d.iter().filter_map(number).collect())
            .unwrap_or_default(),
        start: input.get("start").and_then(number),
    }
}

/// The desktop app's next-step box: `{"recap": …, "ask": …, "actions": [{"label": …}, {"action":
/// "commit"}]}`. The app's own actions (commit, a pull request) are buttons only on the Mac.
fn next_step(input: &Value) -> ToolKind {
    let trimmed = |key: &str| input.get(key).and_then(Value::as_str).map(|t| t.trim().to_string());
    let actions = input.get("actions").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    ToolKind::NextStep {
        recap: trimmed("recap").unwrap_or_default(),
        ask: trimmed("ask").filter(|a| !a.is_empty()),
        replies: actions
            .iter()
            .filter(|action| action.get("action").and_then(Value::as_str).is_none())
            .filter_map(|action| {
                action.get("label")?.as_str().map(str::trim).filter(|l| !l.is_empty()).map(str::to_string)
            })
            .collect(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn items(line: Value) -> Vec<Item> {
        record(0, &serde_json::to_vec(&line).unwrap()).items
    }

    fn user(content: Value) -> Vec<Item> {
        items(json!({"type": "user", "message": {"content": content}}))
    }

    fn notice(notice: Notice) -> Item {
        Item::Notice { notice }
    }

    fn said(text: &str) -> Item {
        Item::User { text: text.into(), pictures: Vec::new() }
    }

    /// The transcript the iOS parity test reads too: every line's record, as committed beside it.
    /// `AEON_BLESS=1` writes them anew after a deliberate change.
    #[test]
    fn records_of_the_fixture_session() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../ios/AeonCore/Tests/AeonCoreTests/Fixtures");
        let transcript = std::fs::read(dir.join("claude-session.jsonl")).unwrap();
        let records: Vec<Record> = transcript
            .split_inclusive(|b| *b == b'\n')
            .enumerate()
            .map(|(line, raw)| record(line as u64, raw))
            .collect();
        let path = dir.join("claude-session.records.json");
        let written = serde_json::to_string_pretty(&records).unwrap() + "\n";
        if std::env::var_os("AEON_BLESS").is_some() {
            std::fs::write(&path, &written).unwrap();
        }
        let committed = std::fs::read_to_string(&path).unwrap();
        assert!(committed == written, "the records changed; look at them and bless them with AEON_BLESS=1");
    }

    /// Real sessions for the iOS parity test (`TimelineParityTests`): each transcript of
    /// `AEON_PARITY_SOURCE` (a `~/.claude/projects`), the newest `AEON_PARITY_LIMIT` of them, as
    /// an older Mac sends its lines (`<id>.entries.jsonl`) and as this one does
    /// (`<id>.records.jsonl`), into `AEON_PARITY_DIR`. They are the owner's sessions: keep them
    /// out of the repository.
    #[test]
    #[ignore = "writes real sessions out; run by hand with AEON_PARITY_SOURCE and AEON_PARITY_DIR"]
    fn parity_corpus() {
        let source = std::path::PathBuf::from(std::env::var_os("AEON_PARITY_SOURCE").expect("AEON_PARITY_SOURCE"));
        let out = std::path::PathBuf::from(std::env::var_os("AEON_PARITY_DIR").expect("AEON_PARITY_DIR"));
        let limit = std::env::var("AEON_PARITY_LIMIT").ok().and_then(|l| l.parse().ok()).unwrap_or(usize::MAX);
        std::fs::create_dir_all(&out).unwrap();
        for file in crate::index::Index::files(&source).unwrap().into_iter().take(limit) {
            let id = file.path.file_stem().unwrap().to_string_lossy().to_string();
            let transcript = std::fs::read(&file.path).unwrap();
            let (mut entries, mut records) = (Vec::new(), Vec::new());
            for (line, raw) in transcript.split_inclusive(|b| *b == b'\n').filter(|l| l.ends_with(b"\n")).enumerate() {
                entries.extend_from_slice(&crate::light::line(raw));
                entries.push(b'\n');
                serde_json::to_writer(&mut records, &record(line as u64, raw)).unwrap();
                records.push(b'\n');
            }
            std::fs::write(out.join(format!("{id}.entries.jsonl")), entries).unwrap();
            std::fs::write(out.join(format!("{id}.records.jsonl")), records).unwrap();
        }
    }

    #[test]
    fn a_person_s_words_without_what_claude_code_wraps_them_in() {
        assert_eq!(user(json!("  Fix it  ")), vec![said("Fix it")]);
        assert_eq!(user(json!("<system-reminder>x</system-reminder>")), vec![]);
        assert_eq!(user(json!("Caveat: The messages below were generated")), vec![]);
        assert_eq!(
            user(json!("<command-name>review</command-name><command-args>12</command-args>")),
            vec![said("/review 12")]
        );
        assert_eq!(user(json!("<command-message>x</command-message>")), vec![]);
        assert_eq!(user(json!("see <pasted_content id=\"2\">log</pasted_content>")), vec![said("see log")]);
        assert_eq!(user(json!("<pasted_content> </pasted_content>")), vec![]);
        // Meta lines, a subagent's and the summary a compaction leaves say nothing.
        for flag in ["isMeta", "isSidechain", "isCompactSummary"] {
            assert_eq!(items(json!({"type": "user", flag: true, "message": {"content": "hi"}})), vec![]);
        }
    }

    #[test]
    fn a_turn_the_desktop_app_continues_by_itself_is_nobody_s_words() {
        let started =
            |by: &str, text: &str| items(json!({"type": "user", "turnOrigin": by, "message": {"content": text}}));
        let continued = "The app was quit while you were working. Please continue from where you left off.";
        assert_eq!(started("auto_continuation", continued), vec![]);
        assert_eq!(started("human", "Continue"), vec![said("Continue")]);
        // The desktop app writes a session's task, from the session that started it, in a turn it
        // starts too; that one stays.
        let task = "Background (from the session that started this one): fix the build";
        assert_eq!(started("host_synthetic", task), vec![said(task)]);
    }

    #[test]
    fn what_claude_code_puts_in_a_turn_is_a_notice() {
        assert_eq!(user(json!("[Request interrupted by user]")), vec![notice(Notice::Interrupted)]);
        assert_eq!(
            user(json!("<local-command-stdout>Set to \u{1b}[1mopus\u{1b}[22m `x`</local-command-stdout>")),
            vec![notice(Notice::CommandOutput { text: "Set to opus x".into() })]
        );
        // A compaction has a notice of its own; empty output has none.
        assert_eq!(user(json!("<local-command-stdout>Compacted. ctrl+o</local-command-stdout>")), vec![]);
        assert_eq!(user(json!("<local-command-stderr></local-command-stderr>")), vec![]);
        assert_eq!(
            items(json!({"type": "user", "origin": {"kind": "peer", "name": "Explore"}, "message": {"content": "r"}})),
            vec![notice(Notice::Report { from: Some("Explore".into()) })]
        );
        assert_eq!(
            items(json!({"type": "system", "subtype": "compact_boundary", "compactMetadata": {"preTokens": 9}})),
            vec![notice(Notice::Compacted)]
        );
    }

    #[test]
    fn a_background_task_s_end_tells_how_and_which_call() {
        let end = |status: &str, summary: &str| {
            user(json!(format!(
                "<task-notification><tool-use-id>t</tool-use-id><status>{status}</status><summary>{summary}</summary></task-notification>"
            )))
        };
        assert_eq!(
            end("failed", r#"Background command "Build" failed (exit code 2)"#),
            vec![
                notice(Notice::Task { name: Some("Build".into()), status: TaskStatus::Failed }),
                Item::TaskEnded { call: "t".into(), status: TaskStatus::Failed, exit_code: Some(2) },
            ]
        );
        assert_eq!(end("Killed", "stopped")[0], notice(Notice::Task { name: None, status: TaskStatus::Stopped }));
        // A command that ended by itself with an error is told by its exit code.
        assert_eq!(
            end("completed", r#"Background command "Lint" completed (exit code 1)"#)[1],
            Item::TaskEnded { call: "t".into(), status: TaskStatus::Finished, exit_code: Some(1) }
        );
        // Without the call, only the notice.
        assert_eq!(user(json!("<task-notification><status>completed</status></task-notification>")).len(), 1);
        // An agent waiting on background work of its own has ended nothing, its call neither.
        let waiting = |summary: &str, note: &str| {
            user(json!(format!(
                "<task-notification><tool-use-id>t</tool-use-id><status>completed</status><summary>{summary}</summary><note>{note}</note></task-notification>"
            )))
        };
        let note = "This agent stopped with background work of its own still running. It may resume on its own.";
        assert_eq!(waiting(r#"Agent "Measure" is waiting on its own background work"#, note), vec![]);
        assert_eq!(waiting(r#"Agent "Measure" is waiting on its own background work"#, ""), vec![]);
        assert_eq!(
            waiting(r#"Agent "Measure" completed"#, "A task-notification fires each time this agent stops.")[0],
            notice(Notice::Task { name: Some("Measure".into()), status: TaskStatus::Finished })
        );
    }

    #[test]
    fn messages_sent_while_claude_worked_join_the_turn() {
        let queued = |attachment: Value| items(json!({"type": "attachment", "attachment": attachment}));
        assert_eq!(queued(json!({"type": "queued_command", "prompt": "and the README"})), vec![said("and the README")]);
        assert_eq!(queued(json!({"type": "queued_command", "prompt": "ls", "commandMode": "bash"})), vec![]);
        assert_eq!(
            queued(json!({"type": "queued_command", "prompt": "x", "origin": {"kind": "peer"}})),
            vec![notice(Notice::Report { from: None })]
        );
        assert_eq!(queued(json!({"type": "deferred_tools_delta"})), vec![]);
        let sidechain =
            json!({"type": "attachment", "isSidechain": true, "attachment": {"type": "queued_command", "prompt": "x"}});
        assert_eq!(items(sidechain), vec![]);
    }

    #[test]
    fn pictures_are_numbered_as_images_finds_them() {
        let image = json!({"type": "image", "source": {"type": "base64", "data": "AAAA"}});
        let got = user(json!([
            image,
            {"type": "tool_result", "tool_use_id": "r", "content": [{"type": "text", "text": "shot"}, image, image]},
            {"type": "text", "text": "look"},
            image,
        ]));
        let numbers = |pictures: &[Picture]| pictures.iter().map(|p| p.index).collect::<Vec<_>>();
        let Item::User { text, pictures } = &got[0] else { panic!("{got:?}") };
        assert_eq!((text.as_str(), numbers(pictures)), ("look", vec![0, 3]));
        let Item::Result(result) = &got[1] else { panic!("{got:?}") };
        assert_eq!((result.output.as_str(), numbers(&result.pictures)), ("shot", vec![1, 2]));
    }

    #[test]
    fn files_given_to_the_person_come_with_the_call_s_result() {
        let given = |path: &str, picture: bool| {
            json!({"path": path, "size": 9, "isImage": picture, "media_type": "x", "pathValidated": true,
                "image_width": 780, "image_height": 1688})
        };
        let image = json!({"type": "image", "source": {"type": "base64", "data": "AAAA"}});
        let got = items(json!({
            "type": "user",
            "toolUseResult": {"caption": "Screens", "display": "render",
                "attachments": [given("/s/one.png", true), given("/s/notes.md", false), given("/s/two.png", true)]},
            "message": {"content": [
                {"type": "tool_result", "tool_use_id": "f", "content": [{"type": "text", "text": "3 files delivered to user."}, image]},
            ]},
        }));
        let Item::Result(result) = &got[0] else { panic!("{got:?}") };
        // Numbered after the result's own picture, where `images` finds each file.
        let file = |index, path: &str| Picture { index, width: Some(780), height: Some(1688), path: Some(path.into()) };
        assert_eq!(result.pictures[1..], [file(1, "/s/one.png"), file(2, "/s/two.png")]);
        assert_eq!(result.files, vec!["/s/notes.md"]);
        assert_eq!(result.output, "3 files delivered to user.");

        let call = tool(
            "SendUserFile",
            &json!({"files": ["/s/one.png", {"file_name": "kept.pdf"}], "caption": " Screens\nof it ", "status": "normal"}),
        );
        assert_eq!(
            call.kind,
            ToolKind::Files {
                caption: Some(" Screens\nof it ".into()),
                paths: vec!["/s/one.png".into(), "kept.pdf".into()]
            }
        );
        assert_eq!(call.subject, Some(Subject::Text("Screens".into())));
        assert_eq!(call.args.len(), 3, "a permission's card shows what the call was given");
        let bare = |files: Value| tool("SendUserFile", &json!({"files": files, "caption": " "}));
        assert_eq!(bare(json!(["/s/one.png"])).subject, Some(Subject::Path("/s/one.png".into())));
        assert_eq!(bare(json!(["/s/one.png", "/s/two.png"])).subject, None);
        assert_eq!(bare(json!(["a"])).kind, ToolKind::Files { caption: None, paths: vec!["a".into()] });
    }

    #[test]
    fn an_edit_s_hunks_come_with_its_line_s_only_result() {
        let patch = json!([{"oldStart": 3, "newStart": 3, "lines": [" a", "-b", "+c", "+d", "\\ No newline"]}]);
        let line = |results: Value| {
            items(json!({"type": "user", "toolUseResult": {"structuredPatch": patch}, "message": {"content": results}}))
        };
        let got = line(json!([{"type": "tool_result", "tool_use_id": "e", "content": "ok"}]));
        let Item::Result(result) = &got[0] else { panic!("{got:?}") };
        let hunk = &result.hunks.as_ref().unwrap()[0];
        assert_eq!((hunk.old_start, hunk.old_count, hunk.new_start, hunk.new_count), (3, 2, 3, 3));
        let two = line(json!([
            {"type": "tool_result", "tool_use_id": "e", "content": "ok"},
            {"type": "tool_result", "tool_use_id": "f", "content": "ok"},
        ]));
        assert!(two.iter().all(|item| matches!(item, Item::Result(r) if r.hunks.is_none())));
    }

    #[test]
    fn answers_come_from_the_result_whoever_wrote_it() {
        let answers =
            said_answers(r#"The user answered: "A, b?"="x", "C?"="y, z", "D"="[No preference]". Go on"#).unwrap();
        let pairs: Vec<(&str, Option<&str>)> =
            answers.iter().map(|a| (a.question.as_str(), a.answer.as_deref())).collect();
        assert_eq!(pairs, vec![("A, b?", Some("x")), ("C?", Some("y, z")), ("D", None)]);
        let previewed =
            said_answers("Answered: \"Q\"=\"Wide\" selected preview:\n[ wide ], \"R\"=\"r\". Go on").unwrap();
        assert_eq!(previewed.iter().map(|a| a.answer.as_deref()).collect::<Vec<_>>(), vec![Some("Wide"), Some("r")]);
        assert_eq!(said_answers(r#"print(", ".join(["a"="b"]))"#), None);
        assert_eq!(said_answers("plain output"), None);
        let given = Map::from_iter([("Q".to_string(), json!(["a", "b"]))]);
        // Several options picked read as Claude Code tells them to Claude.
        assert_eq!(given_answers(&given), vec![Answer { question: "Q".into(), answer: Some("a,b".into()) }]);
    }

    #[test]
    fn claude_s_reply_without_what_nobody_said() {
        let reply = |message: Value| items(json!({"type": "assistant", "message": message}));
        assert_eq!(
            reply(json!({"model": "<synthetic>", "content": [{"type": "text", "text": "No response requested."}]})),
            vec![]
        );
        assert_eq!(
            reply(json!({"content": [
                {"type": "text", "text": "  "},
                {"type": "text", "text": " Done. "},
                {"type": "thinking", "thinking": " hm "},
                {"type": "redacted_thinking", "data": "x"},
                {"type": "tool_use", "id": "x"},
            ]})),
            vec![
                Item::Text { text: "Done.".into() },
                Item::Thinking { text: "hm".into() },
                Item::Thinking { text: String::new() },
            ]
        );
    }

    #[test]
    fn meta_tells_where_claude_works_and_how_full_its_context_is() {
        let record = |line: Value| record(0, &serde_json::to_vec(&line).unwrap());
        let answer = record(json!({"type": "assistant", "cwd": "/a", "gitBranch": "b",
            "message": {"content": [], "usage": {"input_tokens": 1, "cache_read_input_tokens": 2}}}));
        assert_eq!(
            answer.meta,
            Meta { cwd: Some("/a".into()), branch: Some("b".into()), context_tokens: Some(3), compacted: None }
        );
        // An error was given nothing; a subagent's answer isn't the session's.
        let error = record(json!({"type": "assistant", "message": {"content": [], "usage": {"input_tokens": 0}}}));
        assert_eq!(error.meta.context_tokens, None);
        let side = record(json!({"type": "assistant", "isSidechain": true, "message": {"usage": {"input_tokens": 5}}}));
        assert_eq!(side.meta.context_tokens, None);
        let compacted =
            record(json!({"type": "system", "subtype": "compact_boundary", "compactMetadata": {"preTokens": 9.0}}));
        assert_eq!(compacted.meta.compacted, Some(Compaction { pre_tokens: Some(9) }));
        // Lines a client doesn't draw tell nothing, not even where Claude works.
        assert!(record(json!({"type": "progress", "cwd": "/a"})).meta.is_empty());
        assert_eq!(super::record(4, b"{broken"), Record { line: 4, ..Record::default() });
    }

    #[test]
    fn a_call_is_named_as_a_line_about_it_reads() {
        let subject = |name: &str, input: Value| tool(name, &input).subject;
        let text = |t: &str| Some(Subject::Text(t.into()));
        assert_eq!(subject("Bash", json!({"command": "cd /a && cd 'b c'; make\nmake test"})), text("make"));
        assert_eq!(subject("Bash", json!({"command": "\nsleep 1\nexit"})), text("sleep 1\nexit"));
        assert_eq!(subject("Bash", json!({"command": "cd /a &&"})), text("cd /a &&"));
        assert_eq!(subject("Grep", json!({"pattern": "x", "path": "/a/b"})), Some(Subject::Path("/a/b".into())));
        assert_eq!(subject("Glob", json!({"pattern": "*.rs"})), text("*.rs"));
        assert_eq!(subject("KillShell", json!({"shell_id": "s"})), None);
        assert_eq!(subject("Artifact", json!({"file_path": "/a/r.html", "title": "R"})), text("R"));
        assert_eq!(subject("Artifact", json!({"file_path": "/a/r.html"})), text("r.html"));
        assert_eq!(subject("Task", json!({"description": "d", "prompt": "p"})), None);
        assert_eq!(subject("TodoWrite", json!({"todos": []})), None);
        assert_eq!(subject("mcp__x__y", json!({"title": "T", "body": "b"})), text("T"));
        assert_eq!(subject("mcp__x__y", json!({"name": "two\nlines", "id": "7"})), text("7"));
        assert_eq!(tool("mcp__github__create__issue", &json!({})).name, "github · create__issue");
        assert_eq!(tool("mcp__solo", &json!({})).name, "solo");
    }

    #[test]
    fn a_call_s_kind_holds_what_a_client_needs_of_it() {
        let bash = tool("Bash", &json!({"command": "make", "run_in_background": "true", "timeout": 5}));
        assert_eq!(bash.kind, ToolKind::Command { command: "make".into(), description: None, background: true });
        assert!(bash.args.is_empty(), "a command's kind holds it");
        let read = tool("Read", &json!({"file_path": "/a", "limit": 5}));
        assert_eq!((read.kind, read.args.len()), (ToolKind::Read, 2));
        assert_eq!(tool("NotebookEdit", &json!({"cell_id": "c"})).kind, ToolKind::Edit { edits: None });
        assert_eq!(
            tool("mcp__ccd_turn__update_plan", &json!({"done": [1, 2.5, 0, -1, "x"], "start": 0})).kind,
            ToolKind::Progress { items: None, advance: false, done: vec![1, 2], start: None }
        );
        assert_eq!(
            tool(
                "mcp__ccd_turn__wrap_up",
                &json!({"recap": "r", "ask": "  ", "actions": [{"label": "a", "action": "commit"}]})
            )
            .kind,
            ToolKind::NextStep { recap: "r".into(), ask: None, replies: vec![] }
        );
        assert_eq!(tool("mcp__ccd_turn__other", &json!({})).kind, ToolKind::Internal);
        assert_eq!(tool("ToolSearch", &json!({})).kind, ToolKind::Internal);
    }
}
