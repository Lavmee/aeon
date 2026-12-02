//! Claude Code's `stream-json` in a run, read as the run's events (`RunEvent`): what a client
//! shows of Claude at work, while the conversation itself comes from the transcript.

use aeon_proto::run::{RunEvent, RunTask, TurnOutcome};
use serde_json::Value;

fn text<'a>(msg: &'a Value, key: &str) -> Option<&'a str> {
    msg.get(key).and_then(Value::as_str)
}

/// The message comes from a subagent: it names the call that started the subagent.
fn parent(msg: &Value) -> Option<&str> {
    text(msg, "parent_tool_use_id")
}

/// The session Claude Code is up in, from its `system` `init`.
pub fn started(msg: &Value) -> Option<RunEvent> {
    if text(msg, "subtype") != Some("init") {
        return None;
    }
    Some(RunEvent::Started { session_id: text(msg, "session_id")?.into() })
}

/// A partial event of the main thread's thinking: a thought begins, or more of its words come.
/// `None` for every other partial event: text, tool input, a subagent's.
pub fn thinking(msg: &Value) -> Option<RunEvent> {
    if parent(msg).is_some() {
        return None;
    }
    let event = msg.get("event")?;
    match text(event, "type")? {
        "content_block_start" if event.pointer("/content_block/type").and_then(Value::as_str) == Some("thinking") => {
            Some(RunEvent::ThinkingStarted)
        }
        "content_block_delta" if event.pointer("/delta/type").and_then(Value::as_str) == Some("thinking_delta") => {
            Some(RunEvent::Thinking { text: event.pointer("/delta/thinking")?.as_str()?.into() })
        }
        _ => None,
    }
}

/// An `assistant` message of the main thread: one of its blocks has ended, a thought among them.
pub fn ends_a_block(msg: &Value) -> bool {
    text(msg, "type") == Some("assistant") && parent(msg).is_none()
}

/// The calls a subagent's message makes, each with the call that started the subagent: what
/// tells whose a permission request is.
pub fn calls_under(msg: &Value) -> impl Iterator<Item = (String, String)> + '_ {
    let blocks = parent(msg).and(msg.pointer("/message/content").and_then(Value::as_array));
    blocks
        .into_iter()
        .flatten()
        .filter(|block| text(block, "type") == Some("tool_use"))
        .filter_map(move |block| Some((text(block, "id")?.to_string(), parent(msg)?.to_string())))
}

/// Claude Code's `system` `status`: whether it compacts the conversation. `None` for the other
/// `system` messages.
pub fn compacting(msg: &Value) -> Option<bool> {
    (text(msg, "subtype") == Some("status")).then(|| text(msg, "status") == Some("compacting"))
}

/// The task a `system` `task_started` begins.
pub fn task(msg: &Value) -> Option<RunTask> {
    Some(RunTask { id: text(msg, "task_id")?.into(), title: text(msg, "description").map(str::to_string) })
}

/// What a turn's `result` tells, besides what the run measures itself.
pub struct TurnEnd {
    pub outcome: TurnOutcome,
    pub error: Option<String>,
    pub duration_ms: Option<u64>,
    pub steps: Option<u32>,
    /// Claude Code's `total_cost_usd`: the session's, from its start, at the API's prices.
    pub session_cost_usd: Option<f64>,
}

/// A `result`; `stopped` when someone stopped the turn. Claude Code ends a stopped turn as failed:
/// one that ended well although stopped was over before the stop came, and it is done.
pub fn turn_end(result: &Value, stopped: bool) -> TurnEnd {
    let failed = result.get("is_error").and_then(Value::as_bool) == Some(true);
    let outcome = match text(result, "subtype") {
        _ if failed && stopped => TurnOutcome::Stopped,
        Some("error_max_turns") => TurnOutcome::StepLimit,
        _ if failed => TurnOutcome::Failed,
        _ => TurnOutcome::Done,
    };
    TurnEnd {
        outcome,
        error: (failed && !stopped).then(|| text(result, "result").map(str::to_string)).flatten(),
        duration_ms: result.get("duration_ms").and_then(Value::as_u64),
        steps: result.get("num_turns").and_then(Value::as_u64).map(|n| n as u32),
        session_cost_usd: result.get("total_cost_usd").and_then(Value::as_f64),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_the_main_threads_thinking_is_told() {
        let start = json!({"type": "stream_event", "parent_tool_use_id": null,
            "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "signature": ""}}});
        assert_eq!(thinking(&start), Some(RunEvent::ThinkingStarted));
        let words = json!({"type": "stream_event",
            "event": {"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "Let me"}}});
        assert_eq!(thinking(&words), Some(RunEvent::Thinking { text: "Let me".into() }));
        let said = json!({"type": "stream_event",
            "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "Hi"}}});
        assert_eq!(thinking(&said), None, "Claude's words come with the transcript");
        let agents = json!({"type": "stream_event", "parent_tool_use_id": "toolu_task",
            "event": {"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "Hm"}}});
        assert_eq!(thinking(&agents), None, "a subagent's thinking isn't Claude's");
    }

    #[test]
    fn a_subagents_calls_name_the_call_that_started_it() {
        let msg = json!({"type": "assistant", "parent_tool_use_id": "toolu_task", "message": {"content": [
            {"type": "text", "text": "Running"},
            {"type": "tool_use", "id": "toolu_bash", "name": "Bash", "input": {}},
        ]}});
        assert_eq!(calls_under(&msg).collect::<Vec<_>>(), [("toolu_bash".to_string(), "toolu_task".to_string())]);
        assert!(!ends_a_block(&msg), "a subagent's block isn't the main thread's");
        let main = json!({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_x"}]}});
        assert_eq!(calls_under(&main).count(), 0);
        assert!(ends_a_block(&main));
    }

    #[test]
    fn a_stopped_turn_is_stopped_only_if_it_failed() {
        let failed =
            json!({"type": "result", "subtype": "error_during_execution", "is_error": true, "result": "Aborted"});
        assert_eq!(turn_end(&failed, true).outcome, TurnOutcome::Stopped);
        assert_eq!(turn_end(&failed, true).error, None, "a stop is no error");
        let end = turn_end(&failed, false);
        assert_eq!((end.outcome, end.error.as_deref()), (TurnOutcome::Failed, Some("Aborted")));
        let done = json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 4,
            "duration_ms": 9000, "total_cost_usd": 0.42});
        let end = turn_end(&done, true);
        assert_eq!((end.outcome, end.steps, end.duration_ms), (TurnOutcome::Done, Some(4), Some(9000)));
        assert_eq!(end.session_cost_usd, Some(0.42));
        let steps = json!({"type": "result", "subtype": "error_max_turns", "is_error": false});
        assert_eq!(turn_end(&steps, false).outcome, TurnOutcome::StepLimit);
    }

    #[test]
    fn compacting_is_the_status_that_says_so() {
        assert_eq!(compacting(&json!({"type": "system", "subtype": "status", "status": "compacting"})), Some(true));
        assert_eq!(compacting(&json!({"type": "system", "subtype": "status", "status": null})), Some(false));
        assert_eq!(compacting(&json!({"type": "system", "subtype": "init"})), None);
    }
}
