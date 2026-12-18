//! Codex reports one patch spanning several files. Aeon's Changes view keeps the path
//! and the numbered hunks of each file together, one tool call per file.

use aeon_proto::timeline::{Hunk, TextEdit, ToolKind};
use serde_json::Value;

pub fn edit(change: &Value) -> (ToolKind, Option<Vec<Hunk>>) {
    let diff = change["diff"].as_str().unwrap_or_default();
    match change["kind"]["type"].as_str() {
        Some("add") => (ToolKind::Write { content: diff.into() }, Some(vec![])),
        Some("delete") => {
            (ToolKind::Edit { edits: Some(vec![TextEdit { old: diff.into(), new: String::new() }]) }, None)
        }
        _ => {
            let hunks = parse(diff);
            if hunks.is_empty() {
                return (ToolKind::Edit { edits: None }, None);
            }
            let edits = hunks
                .iter()
                .map(|h| {
                    let side = |skip| {
                        h.lines
                            .iter()
                            .filter(|s| !s.starts_with(skip) && !s.starts_with('\\'))
                            .filter_map(|s| s.get(1..))
                            .collect::<Vec<_>>()
                            .join("\n")
                    };
                    TextEdit { old: side('+'), new: side('-') }
                })
                .collect();
            (ToolKind::Edit { edits: Some(edits) }, Some(hunks))
        }
    }
}

fn parse(diff: &str) -> Vec<Hunk> {
    fn range(token: &str) -> Option<(u64, u64)> {
        let (start, count) = token.split_once(',').unwrap_or((token, "1"));
        Some((start.parse().ok()?, count.parse().ok()?))
    }
    fn header(line: &str) -> Option<Hunk> {
        let mut fields = line.strip_prefix("@@ ")?.split_whitespace();
        let (old_start, old_count) = range(fields.next()?.strip_prefix('-')?)?;
        let (new_start, new_count) = range(fields.next()?.strip_prefix('+')?)?;
        Some(Hunk { old_start, old_count, new_start, new_count, lines: vec![] })
    }
    let mut hunks = Vec::new();
    for line in diff.lines() {
        if let Some(h) = header(line) {
            hunks.push(h);
        } else if let Some(h) = hunks.last_mut()
            && line.starts_with(['+', '-', ' ', '\\'])
        {
            h.lines.push(line.into());
        }
    }
    hunks
}
