//! History and notifications use the same item types. App Server can replay a completed
//! item on resume, and a turn's summary can contain only its last message. Only the full
//! item stream and the turn boundary count towards the client's next line.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use aeon_proto::host::Image;
use aeon_proto::timeline::{CallResult, Compaction, Item, Notice, Picture, Record, Subject, Tool, ToolKind};
use aeon_proto::{MessageHit, truncate};
use anyhow::{Context, Result};
use serde_json::{Value, json};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

use super::{array, patch, string};
use crate::{images, search::Query};

#[derive(Default)]
pub struct Timeline {
    pub records: Vec<Record>,
    pictures: HashMap<(u64, u32), Image>,
    seen: HashSet<(String, String, Part)>,
}

#[derive(Hash, Eq, PartialEq)]
enum Part {
    Call,
    Content,
    End,
}

fn timestamp(ms: Option<u64>) -> Option<String> {
    OffsetDateTime::from_unix_timestamp_nanos(i128::from(ms?) * 1_000_000).ok()?.format(&Rfc3339).ok()
}

fn seconds(value: &Value) -> Option<u64> {
    value.as_u64()?.checked_mul(1000)
}

impl Timeline {
    pub fn turn(&mut self, turn: &Value) {
        let Some(id) = turn["id"].as_str() else { return };
        if turn["itemsView"] != "summary" {
            for item in array(&turn["items"]) {
                let complete = item["status"] != "inProgress"
                    && (turn["status"] != "inProgress"
                        || item["completedAtMs"].is_number()
                        || item["type"] == "userMessage");
                self.item(id, item, complete, seconds(&turn["startedAt"]));
            }
        }
        let end = match turn["status"].as_str() {
            Some("failed") => Item::TurnError {
                kind: "codex".into(),
                text: string(&turn["error"]["message"]).unwrap_or_else(|| "Codex".into()),
            },
            Some("interrupted") => Item::Notice { notice: Notice::Interrupted },
            Some("completed") => Item::TurnEnded { duration_ms: turn["durationMs"].as_u64().unwrap_or(0) },
            _ => return,
        };
        if self.seen.insert((id.into(), String::new(), Part::End)) {
            self.push(end, seconds(&turn["completedAt"]));
        }
    }

    fn push(&mut self, item: Item, at: Option<u64>) {
        let mut record = Record { line: self.records.len() as u64, time: timestamp(at), ..Record::default() };
        if matches!(item, Item::Notice { notice: Notice::Compacted }) {
            record.meta.compacted = Some(Compaction::default());
        }
        record.items.push(item);
        self.records.push(record);
    }

    pub fn item(&mut self, turn: &str, item: &Value, complete: bool, at: Option<u64>) {
        let Some(id) = item["id"].as_str() else { return };
        let started = item["startedAtMs"].as_u64().or(at);
        if item["type"] == "fileChange" && array(&item["changes"]).len() > 1 {
            for (index, change) in array(&item["changes"]).iter().enumerate() {
                let call = if index == 0 { id.to_string() } else { format!("{id}:{index}") };
                let file = json!({"id":call,"type":"fileChange","changes":[change],"status":item["status"],
                    "startedAtMs":started,"completedAtMs":item["completedAtMs"]});
                self.item(turn, &file, complete, at);
            }
            return;
        }
        let key = |part| (turn.to_owned(), id.to_owned(), part);
        let tool = tool(item);
        if let Some(tool) = &tool
            && self.seen.insert(key(Part::Call))
        {
            self.push(Item::Call { id: id.into(), tool: tool.clone() }, started);
        }
        if !complete || !self.seen.insert(key(Part::Content)) {
            return;
        }
        let line = self.records.len() as u64;
        let text = || string(&item["text"]).unwrap_or_default();
        let content = match item["type"].as_str().unwrap_or_default() {
            "userMessage" => {
                let mut words = vec![];
                let mut pictures = vec![];
                for block in array(&item["content"]) {
                    match block["type"].as_str() {
                        Some("text") => {
                            if let Some(s) = string(&block["text"]) {
                                words.push(s)
                            }
                        }
                        Some("image") => {
                            if let Some(image) = inline(&block["url"]) {
                                pictures.push(self.picture(line, pictures.len() as u32, image));
                            }
                        }
                        Some("mention" | "skill" | "localImage" | "localAudio") => {
                            if let Some(s) = string(&block["name"]).or_else(|| string(&block["path"]))
                                && !words.iter().any(|text| text.contains(&format!("[Attached: {s}]")))
                            {
                                words.push(s)
                            }
                        }
                        _ => {}
                    }
                }
                Item::User { text: words.join("\n"), pictures }
            }
            "agentMessage" | "plan" | "exitedReviewMode" => {
                Item::Text { text: string(&item["review"]).unwrap_or_else(text) }
            }
            "reasoning" => Item::Thinking {
                text: array(&item["summary"]).iter().filter_map(Value::as_str).collect::<Vec<_>>().join("\n"),
            },
            "contextCompaction" => Item::Notice { notice: Notice::Compacted },
            _ if tool.is_some() => {
                let mut result = CallResult {
                    call: id.into(),
                    error: matches!(item["status"].as_str(), Some("failed" | "declined")) || item["success"] == false,
                    output: output(item),
                    hunks: if item["type"] == "fileChange" { patch::edit(&item["changes"][0]).1 } else { None },
                    ..CallResult::default()
                };
                if item["type"] == "imageGeneration"
                    && let Some(data) = string(&item["result"])
                {
                    result.pictures.push(self.picture(line, 0, Image { media_type: "image/png".into(), data }));
                }
                for block in array(&item["result"]["content"]).iter().chain(array(&item["contentItems"])) {
                    let image = if block["type"] == "image"
                        && block["mimeType"].as_str().is_some_and(|m| m.starts_with("image/"))
                    {
                        string(&block["data"])
                            .map(|data| Image { media_type: block["mimeType"].as_str().unwrap().into(), data })
                    } else {
                        inline(&block["imageUrl"])
                    };
                    if let Some(image) = image {
                        result.pictures.push(self.picture(line, result.pictures.len() as u32, image));
                    }
                }
                Item::Result(result)
            }
            _ => return,
        };
        self.push(content, item["completedAtMs"].as_u64().or(started));
    }

    fn picture(&mut self, line: u64, index: u32, image: Image) -> Picture {
        let size = images::dimensions(&image.data);
        self.pictures.insert((line, index), image);
        Picture { index, width: size.map(|p| p.0), height: size.map(|p| p.1), path: None }
    }

    pub fn image(&self, line: u64, index: u32) -> Result<&Image> {
        self.pictures.get(&(line, index)).context("no such Codex picture")
    }

    pub fn search(&self, session: &str, query: &Query, limit: usize) -> Vec<MessageHit> {
        self.records
            .iter()
            .rev()
            .filter_map(|record| {
                let (role, text) = match record.items.first()? {
                    Item::User { text, .. } => ("user", text),
                    Item::Text { text } => ("assistant", text),
                    _ => return None,
                };
                let (snippet, ranges) = query.snippet(text)?;
                Some(MessageHit {
                    session_id: session.into(),
                    line: record.line,
                    role: role.into(),
                    snippet,
                    ranges,
                    timestamp: record.time.clone(),
                })
            })
            .take(limit)
            .collect()
    }
}

fn inline(url: &Value) -> Option<Image> {
    let (media, data) = url.as_str()?.strip_prefix("data:")?.split_once(";base64,")?;
    media.starts_with("image/").then(|| Image { media_type: media.into(), data: data.into() })
}

/// The phone's attachment lines are text too, so its pending message can settle by text.
/// Only pictures uploaded to Aeon can be turned into Codex local image inputs.
pub fn input(text: &str, uploads: &Path) -> Vec<Value> {
    let mut parts = vec![json!({"type":"text","text":text})];
    for line in text.lines().rev().take_while(|s| s.starts_with("[Attached: ")) {
        if let Some(path) = line.strip_prefix("[Attached: ").and_then(|s| s.strip_suffix(']'))
            && let Ok(real) = Path::new(path).canonicalize()
            && uploads.canonicalize().is_ok_and(|dir| real.starts_with(dir))
            && real.is_file()
            && real
                .extension()
                .and_then(|s| s.to_str())
                .is_some_and(|ext| matches!(ext.to_ascii_lowercase().as_str(), "png" | "jpg" | "jpeg" | "webp" | "gif"))
        {
            parts.push(json!({"type":"localImage","path":real}));
        }
    }
    parts
}

pub fn tool(item: &Value) -> Option<Tool> {
    let name = item["type"].as_str()?;
    let path = |p: &Value| string(p).map(Subject::Path);
    let text = |p: &Value| string(p).map(Subject::Text);
    let (kind, subject) = match name {
        "commandExecution" => (
            ToolKind::Command {
                command: string(&item["command"]).unwrap_or_default(),
                description: string(&item["reason"]),
                background: false,
            },
            text(&item["command"]),
        ),
        "fileChange" => (patch::edit(&item["changes"][0]).0, path(&item["changes"][0]["path"])),
        "imageView" => (ToolKind::Read, path(&item["path"])),
        "imageGeneration" => (ToolKind::Artifact, text(&item["revisedPrompt"])),
        "webSearch" => (ToolKind::WebSearch, text(&item["query"])),
        "collabAgentToolCall" => (
            ToolKind::Agent { agent: string(&item["tool"]), description: string(&item["prompt"]), background: false },
            text(&item["prompt"]),
        ),
        "mcpToolCall" | "dynamicToolCall" => (ToolKind::Other, text(&item["server"])),
        _ => return None,
    };
    let mut args = item["arguments"].as_object().cloned().unwrap_or_default();
    if let Some(changes) = item["changes"].as_array() {
        args.insert("changes".into(), json!(changes));
    }
    Some(Tool { name: string(&item["tool"]).unwrap_or_else(|| name.into()), subject, kind, args })
}

fn output(item: &Value) -> String {
    let out = match item["type"].as_str() {
        Some("commandExecution") => string(&item["aggregatedOutput"]).unwrap_or_default(),
        Some("fileChange") => array(&item["changes"])
            .iter()
            .map(|c| format!("{}\n{}", c["path"].as_str().unwrap_or_default(), c["diff"].as_str().unwrap_or_default()))
            .collect::<Vec<_>>()
            .join("\n"),
        Some("dynamicToolCall" | "mcpToolCall") => string(&item["error"]["message"]).unwrap_or_else(|| {
            array(&item["result"]["content"])
                .iter()
                .chain(array(&item["contentItems"]))
                .filter_map(|b| b["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n")
        }),
        Some("collabAgentToolCall") => item["agentsStates"].to_string(),
        Some("webSearch") => string(&item["query"]).unwrap_or_default(),
        _ => String::new(),
    };
    truncate(&out, 128_000)
}
