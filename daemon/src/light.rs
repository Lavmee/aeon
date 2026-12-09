//! Transcript lines and Claude's events as a phone takes them: pictures without their bytes, texts
//! no longer than a phone shows, and the entries a phone doesn't draw (API request records, file
//! snapshots) as their type alone, so that line numbers still count. A picture keeps its size, and
//! a phone asks for its bytes when it shows it (`images`): a line of screenshots costs more to send
//! and decode than the rest of the session. Of
//! an edit's result only its hunks go, the lines it changed with their numbers: the whole file
//! around them stays. Claude's thinking goes without its signature, which only the API reads and
//! which often outweighs the words. The Mac's files stay whole.

use std::borrow::Cow;

use serde_json::{Value, json};

/// A phone shows at most 20,000 characters of a tool's input or output; the cut stays out of view.
const MAX_TEXT: usize = 24 * 1024;
/// A line shorter than this has nothing to take out, and goes as it is.
pub(crate) const LIGHT_ENOUGH: usize = 32 * 1024;
/// The entries a phone draws; the others go as their type.
const DRAWN: [&str; 3] = ["user", "assistant", "system"];
/// Fields of a drawn entry a phone never reads, which repeat what its message says.
const UNREAD: [&str; 3] = ["toolUseResult", "wireToolInputs", "serverClassifierContext"];

/// What decides how a line goes: serde skips the rest without building it.
#[derive(serde::Deserialize)]
struct Head {
    #[serde(rename = "type")]
    kind: Option<String>,
    subtype: Option<String>,
    timestamp: Option<String>,
    attachment: Option<AttachmentHead>,
}

#[derive(serde::Deserialize)]
struct AttachmentHead {
    #[serde(rename = "type")]
    kind: Option<String>,
}

/// The line as JSON a phone takes. A line that is not JSON goes as an `unparsed` entry.
pub fn line(raw: &[u8]) -> Cow<'_, [u8]> {
    let raw = raw.strip_suffix(b"\n").unwrap_or(raw);
    let Ok(head) = serde_json::from_slice::<Head>(raw) else {
        let unparsed = json!({ "type": "unparsed", "raw": cut(&String::from_utf8_lossy(raw), 2000) });
        return Cow::Owned(serde_json::to_vec(&unparsed).unwrap_or_default());
    };
    // A message sent while Claude worked joins the turn as an attachment: the phone shows it.
    if head.attachment.as_ref().and_then(|a| a.kind.as_deref()) == Some("queued_command")
        && let Some(queued) = queued_command(raw, head.timestamp.clone())
    {
        return Cow::Owned(queued);
    }
    if !head.kind.as_deref().is_some_and(|k| DRAWN.contains(&k)) {
        let mut stub = json!({ "type": head.kind });
        if let Some(subtype) = head.subtype {
            stub["subtype"] = subtype.into();
        }
        if let Some(timestamp) = head.timestamp {
            stub["timestamp"] = timestamp.into();
        }
        return Cow::Owned(serde_json::to_vec(&stub).unwrap_or_default());
    }
    if raw.len() <= LIGHT_ENOUGH && !(head.kind.as_deref() == Some("assistant") && has_signature(raw)) {
        return Cow::Borrowed(raw);
    }
    let Ok(mut value) = serde_json::from_slice::<Value>(raw) else { return Cow::Borrowed(raw) };
    if let Value::Object(map) = &mut value {
        let result = map.get("toolUseResult").and_then(kept_result);
        for field in UNREAD {
            map.remove(field);
        }
        if let Some(result) = result {
            map.insert("toolUseResult".into(), result);
        }
    }
    lighten(&mut value);
    Cow::Owned(serde_json::to_vec(&value).unwrap_or_else(|_| b"{}".to_vec()))
}

/// A message sent while Claude worked, as a phone takes it: what it says (pictures without their
/// bytes), how it came (`prompt`, `task-notification`) and from whom, without the rest.
fn queued_command(raw: &[u8], timestamp: Option<String>) -> Option<Vec<u8>> {
    let value: Value = serde_json::from_slice(raw).ok()?;
    let attachment = value.get("attachment")?;
    let mut prompt = attachment.get("prompt").cloned().unwrap_or(Value::Null);
    lighten(&mut prompt);
    let mut queued = json!({ "type": "queued_command", "prompt": prompt });
    if let Some(mode) = attachment.get("commandMode") {
        queued["commandMode"] = mode.clone();
    }
    // Who sent it, by kind and name: a peer's origin repeats its whole report.
    if let Some(origin) = attachment.get("origin") {
        let mut who = json!({});
        for key in ["kind", "name"] {
            if let Some(v) = origin.get(key) {
                who[key] = v.clone();
            }
        }
        queued["origin"] = who;
    }
    let mut stub = json!({ "type": "attachment", "attachment": queued });
    if let Some(sidechain) = value.get("isSidechain") {
        stub["isSidechain"] = sidechain.clone();
    }
    if let Some(timestamp) = timestamp {
        stub["timestamp"] = timestamp.into();
    }
    serde_json::to_vec(&stub).ok()
}

/// What a tool's result tells beside its text. Of an edit's or a write's, what the phone's changes
/// screen reads: whether it made the file, and its hunks (`oldStart`, `newStart`, the lines with
/// their signs), without the file itself. Of a call that gave the person files, the files
/// (`attachments`): a picture among them is found again by its place there (`images`).
fn kept_result(result: &Value) -> Option<Value> {
    let mut kept = serde_json::Map::new();
    if let Some(patch) = result.get("structuredPatch") {
        kept.insert("structuredPatch".into(), patch.clone());
        if let Some(kind) = result.get("type").and_then(Value::as_str) {
            kept.insert("type".into(), kind.into());
        }
    }
    if let Some(files) = result.get("attachments").filter(|files| files.is_array()) {
        kept.insert("attachments".into(), files.clone());
    }
    (!kept.is_empty()).then_some(Value::Object(kept))
}

/// Whether the line has a thinking block's signature with something in it.
fn has_signature(raw: &[u8]) -> bool {
    const KEY: &[u8] = b"\"signature\":\"";
    raw.windows(KEY.len() + 1).any(|w| w.starts_with(KEY) && w[KEY.len()] != b'"')
}

/// Takes the bytes out of pictures, the signatures out of thinking and cuts long texts,
/// everywhere in `value`.
pub fn lighten(value: &mut Value) {
    match value {
        Value::Object(map) => {
            match map.get("type").and_then(Value::as_str) {
                Some("image") => {
                    if let Some(Value::Object(source)) = map.get_mut("source")
                        && let Some(Value::String(data)) = source.remove("data")
                    {
                        source.insert("omitted_bytes".into(), data.len().into());
                        // Its size stays: a phone gives it room before it asks for the bytes.
                        if let Some((width, height)) = crate::images::dimensions(&data) {
                            source.insert("width".into(), width.into());
                            source.insert("height".into(), height.into());
                        }
                    }
                }
                Some("thinking") => {
                    if let Some(Value::String(signature)) = map.get_mut("signature") {
                        signature.clear();
                    }
                }
                // Thinking the API keeps to itself: nothing a phone can read.
                Some("redacted_thinking") => {
                    if let Some(Value::String(data)) = map.get_mut("data") {
                        data.clear();
                    }
                }
                _ => {}
            }
            for child in map.values_mut() {
                lighten(child);
            }
        }
        Value::Array(items) => items.iter_mut().for_each(lighten),
        Value::String(text) if text.len() > MAX_TEXT => *text = cut(text, MAX_TEXT),
        _ => {}
    }
}

/// The text's first `max` bytes, at a character's edge, and how much more there is on the Mac, in
/// figures only: the line goes to phones in any language.
pub(crate) fn cut(text: &str, max: usize) -> String {
    if text.len() <= max {
        return text.to_string();
    }
    let mut end = max;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}\n… (+{} KB)", &text[..end], (text.len() - end).div_ceil(1024))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn thinking_keeps_its_words_without_its_signature() {
        let raw = r#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Сначала лог CI.","signature":"EqQBCkYIBxgCKkB"}]}}"#;
        let light = line(raw.as_bytes());
        let value: Value = serde_json::from_slice(&light).unwrap();
        let block = &value["message"]["content"][0];
        assert_eq!(block["thinking"], "Сначала лог CI.");
        assert_eq!(block["signature"], "");
        // Already without one: as it is.
        let empty = br#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"","signature":""}]}}"#;
        assert!(matches!(line(empty), Cow::Borrowed(_)));
    }

    #[test]
    fn short_lines_go_as_they_are() {
        let raw = br#"{"type":"user","message":{"content":"hi"}}"#;
        assert!(matches!(line(raw), Cow::Borrowed(_)));
        let not_json = line(b"{broken");
        let v: Value = serde_json::from_slice(&not_json).unwrap();
        assert_eq!(v["type"], "unparsed");
    }

    #[test]
    fn undrawn_entries_go_as_their_type() {
        let raw =
            serde_json::to_vec(&json!({"type": "api-request-blob", "timestamp": "t", "message": "x".repeat(50_000)}))
                .unwrap();
        let v: Value = serde_json::from_slice(&line(&raw)).unwrap();
        assert_eq!(v, json!({"type": "api-request-blob", "timestamp": "t"}));
        let raw = serde_json::to_vec(
            &json!({"type": "user", "toolUseResult": "x".repeat(50_000), "message": {"content": "ok"}}),
        )
        .unwrap();
        let v: Value = serde_json::from_slice(&line(&raw)).unwrap();
        assert!(v.get("toolUseResult").is_none());
        assert_eq!(v["message"]["content"], "ok");
    }

    #[test]
    fn messages_sent_mid_turn_keep_their_words() {
        let raw = serde_json::to_vec(&json!({
            "type": "attachment",
            "timestamp": "t",
            "isSidechain": false,
            "attachment": {"type": "queued_command", "prompt": "потом замердж все pr", "commandMode": "prompt",
                "origin": {"kind": "human"}, "source_uuid": "x"},
            "rendered": [{"content": "<system-reminder>…</system-reminder>"}],
        }))
        .unwrap();
        let v: Value = serde_json::from_slice(&line(&raw)).unwrap();
        assert_eq!(v["attachment"]["prompt"], "потом замердж все pr");
        assert_eq!(v["attachment"]["origin"], json!({"kind": "human"}));
        assert_eq!(v["timestamp"], "t");
        assert!(v.get("rendered").is_none());

        // A peer's report comes once, not again in its origin; other attachments stay their type.
        let report = "x".repeat(40_000);
        let raw = serde_json::to_vec(&json!({
            "type": "attachment",
            "attachment": {"type": "queued_command", "prompt": report, "commandMode": "prompt",
                "origin": {"kind": "peer", "name": "general-purpose", "body": report}},
        }))
        .unwrap();
        let v: Value = serde_json::from_slice(&line(&raw)).unwrap();
        assert_eq!(v["attachment"]["origin"], json!({"kind": "peer", "name": "general-purpose"}));
        assert!(line(&raw).len() < MAX_TEXT + 1000);
        let raw =
            br#"{"type":"attachment","timestamp":"t","attachment":{"type":"deferred_tools_delta","addedNames":["A"]}}"#;
        let v: Value = serde_json::from_slice(&line(raw)).unwrap();
        assert_eq!(v, json!({"type": "attachment", "timestamp": "t"}));
    }

    #[test]
    fn edits_keep_their_hunks_without_the_file() {
        let patch =
            json!([{"oldStart": 5, "oldLines": 2, "newStart": 5, "newLines": 3, "lines": [" a", "-b", "+c", "+d"]}]);
        let raw = serde_json::to_vec(&json!({
            "type": "user",
            "toolUseResult": {"type": "update", "originalFile": "x".repeat(50_000), "content": "y".repeat(50_000), "structuredPatch": patch},
            "message": {"content": [{"type": "tool_result", "content": "ok"}]},
        }))
        .unwrap();
        let v: Value = serde_json::from_slice(&line(&raw)).unwrap();
        assert_eq!(v["toolUseResult"], json!({"type": "update", "structuredPatch": patch}));
        assert!(line(&raw).len() < 1000);
    }

    #[test]
    fn files_given_to_the_person_stay_with_their_result() {
        let files = json!([{"path": "/s/one.png", "size": 3, "isImage": true, "pathValidated": true}]);
        let raw = serde_json::to_vec(&json!({
            "type": "user",
            "toolUseResult": {"caption": "c".repeat(50_000), "attachments": files},
            "message": {"content": [{"type": "tool_result", "content": "1 file delivered to user."}]},
        }))
        .unwrap();
        let v: Value = serde_json::from_slice(&line(&raw)).unwrap();
        assert_eq!(v["toolUseResult"], json!({"attachments": files}));
    }

    #[test]
    fn pictures_lose_their_bytes_and_texts_their_tail() {
        let picture = "A".repeat(100_000);
        let output = "я".repeat(30_000);
        let raw = serde_json::to_vec(&json!({
            "type": "user",
            "message": {"content": [
                {"type": "tool_result", "content": [{"type": "image", "source": {"type": "base64", "data": picture}}]},
                {"type": "tool_result", "content": output},
            ]},
        }))
        .unwrap();
        let light: Value = serde_json::from_slice(&line(&raw)).unwrap();
        let blocks = &light["message"]["content"];
        assert_eq!(blocks[0]["content"][0]["source"]["omitted_bytes"], 100_000);
        assert!(blocks[0]["content"][0]["source"].get("data").is_none());
        let text = blocks[1]["content"].as_str().unwrap();
        assert!(text.len() < MAX_TEXT + 100 && text.ends_with(" KB)"), "{}", &text[text.len() - 40..]);
    }
}
