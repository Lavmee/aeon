//! Claude Code's decisions in the neutral form: which replies Claude takes to a call it asks
//! about, and a reply in the terms of the `aeon` mod's `PermissionRequest` hook and a run's
//! `can_use_tool`.

use aeon_proto::DesktopDecision;
use aeon_proto::decision::{Ask, AskKind, Offer, QuestionReply, Reply};
use aeon_proto::timeline::{Tool, ToolKind};
use serde_json::{Map, Value, json};

/// The plan's modes a phone offers, as Claude Code names them: asking before each edit, or not.
const PLAN_MODES: [&str; 2] = ["default", "acceptEdits"];

/// The scopes Claude allows from now on, each a permission mode the session goes on in.
const EDITS: &str = "edits";
const AUTO: &str = "auto";

/// The mode that lets a scope through: the answer to any call may set the session's mode, which
/// is the only way up for a session open in the desktop app, whose own switch only lowers it from
/// within. Claude Code leaves the mode as it is where Auto is turned off (`disableAutoMode`).
fn mode_of(scope: &str) -> Option<&'static str> {
    match scope {
        EDITS => Some("acceptEdits"),
        AUTO => Some("auto"),
        _ => None,
    }
}

fn always(scope: &str) -> Offer {
    Offer::AllowAlways { scope: scope.into() }
}

/// What Claude asks about the call, and the replies it takes.
pub fn ask(tool: &Tool) -> Ask {
    // Every refusal carries what Claude reads of it: the person's note, or that the questions
    // went unanswered.
    let deny = Offer::Deny { note: true };
    let (kind, offers) = match &tool.kind {
        ToolKind::Question { .. } => (AskKind::Questions, vec![Offer::Answers, deny]),
        ToolKind::Plan { .. } => {
            (AskKind::Plan, vec![Offer::Approve { modes: PLAN_MODES.map(String::from).to_vec() }, Offer::Revise])
        }
        // Claude Code's "Yes, allow all edits" lets every file change through, new files too.
        ToolKind::Edit { .. } | ToolKind::Write { .. } => {
            (AskKind::Permission, vec![Offer::Allow, always(EDITS), always(AUTO), deny])
        }
        _ => (AskKind::Permission, vec![Offer::Allow, always(AUTO), deny]),
    };
    Ask { kind, offers }
}

/// A reply in Claude Code's terms. Plain allow and deny without a message carry nothing else: the
/// call runs with its own input, and the run or the mod says the denial came from afar.
#[derive(Debug, PartialEq)]
pub struct Verdict {
    pub decision: DesktopDecision,
    pub message: Option<String>,
    /// The input the call runs with instead: its own with the answers to Claude's questions.
    pub updated_input: Option<Value>,
    /// Claude Code's `PermissionUpdate` list: the mode the session goes on in.
    pub updated_permissions: Option<Value>,
}

/// The reply to the call of `tool`, which Claude made with `input`; an error when Claude doesn't
/// take that reply to it.
pub fn verdict(reply: Reply, tool: &Tool, input: &Value) -> Result<Verdict, String> {
    let offers = ask(tool).offers;
    let offered = |wanted: fn(&Offer) -> bool| offers.iter().any(wanted);
    let taken = match &reply {
        Reply::Allow => offered(|o| matches!(o, Offer::Allow)),
        Reply::AllowAlways { scope } => offers.contains(&Offer::AllowAlways { scope: scope.clone() }),
        Reply::Deny { message } => {
            offered(|o| matches!(o, Offer::Deny { note: true }))
                || message.is_none() && offered(|o| matches!(o, Offer::Deny { .. }))
        }
        Reply::Answers { .. } => offered(|o| matches!(o, Offer::Answers)),
        Reply::Approve { mode } => offers.iter().any(|o| match o {
            Offer::Approve { modes } => mode.as_ref().is_none_or(|mode| modes.contains(mode)),
            _ => false,
        }),
        Reply::Revise { .. } => offered(|o| matches!(o, Offer::Revise)),
        Reply::Pass => true,
    };
    if !taken {
        return Err(format!("Claude doesn't take that reply to {}", tool.name));
    }
    let allow = |updated_input, updated_permissions| Verdict {
        decision: DesktopDecision::Allow,
        message: None,
        updated_input,
        updated_permissions,
    };
    let deny =
        |message| Verdict { decision: DesktopDecision::Deny, message, updated_input: None, updated_permissions: None };
    Ok(match reply {
        Reply::Allow => allow(None, None),
        // As Claude Code's own "Yes, allow all edits": the session goes on in the scope's mode.
        Reply::AllowAlways { scope } => allow(None, mode_of(&scope).map(set_mode)),
        Reply::Deny { message } | Reply::Revise { message } => deny(message),
        Reply::Answers { answers } => allow(Some(with_answers(input, &answers)), None),
        Reply::Approve { mode } => allow(None, mode.as_deref().map(set_mode)),
        Reply::Pass => Verdict { decision: DesktopDecision::Ask, ..deny(None) },
    })
}

/// `AskUserQuestion`'s input with the person's answers, as Claude Code takes them: by the
/// question's words, the labels picked and what was written, joined.
fn with_answers(input: &Value, answers: &[QuestionReply]) -> Value {
    let by_question: Map<String, Value> = answers
        .iter()
        .map(|a| {
            (
                a.question.clone(),
                Value::from(a.picked.iter().cloned().chain(a.text.clone()).collect::<Vec<_>>().join(", ")),
            )
        })
        .collect();
    let mut input = input.as_object().cloned().unwrap_or_default();
    input.insert("answers".into(), Value::Object(by_question));
    Value::Object(input)
}

fn set_mode(mode: &str) -> Value {
    json!([{"type": "setMode", "mode": mode, "destination": "session"}])
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agents::claude::tool;

    #[test]
    fn answers_go_into_the_questions_input_by_their_words() {
        let input = json!({"questions": [{"question": "Which?", "options": [{"label": "A"}, {"label": "B"}]}]});
        let reply = Reply::Answers {
            answers: vec![QuestionReply {
                question: "Which?".into(),
                picked: vec!["A".into(), "B".into()],
                text: Some("and C".into()),
            }],
        };
        let verdict = verdict(reply, &tool("AskUserQuestion", &input), &input).unwrap();
        assert_eq!(verdict.decision, DesktopDecision::Allow);
        let given = verdict.updated_input.unwrap();
        assert_eq!(given["answers"]["Which?"], "A, B, and C");
        assert_eq!(given["questions"], input["questions"], "the questions stay as Claude asked them");
    }

    #[test]
    fn a_plan_goes_on_in_the_mode_picked() {
        let input = json!({"plan": "1. Do it"});
        let plan = tool("ExitPlanMode", &input);
        let verdict = verdict(Reply::Approve { mode: Some("acceptEdits".into()) }, &plan, &input).unwrap();
        assert_eq!(verdict.updated_permissions.unwrap()[0]["mode"], "acceptEdits");
        let revise = super::verdict(Reply::Revise { message: Some("Smaller".into()) }, &plan, &input).unwrap();
        assert_eq!((revise.decision, revise.message.as_deref()), (DesktopDecision::Deny, Some("Smaller")));
    }

    #[test]
    fn claude_refuses_what_it_doesnt_take() {
        let input = json!({"command": "ls"});
        let command = tool("Bash", &input);
        assert!(verdict(Reply::Answers { answers: vec![] }, &command, &input).is_err());
        assert!(verdict(Reply::Approve { mode: None }, &command, &input).is_err());
        let always = Reply::AllowAlways { scope: "edits".into() };
        assert!(verdict(always.clone(), &command, &input).is_err(), "a command can't turn on accepting edits");
        assert!(verdict(Reply::AllowAlways { scope: "everything".into() }, &command, &input).is_err());
        let write = json!({"file_path": "/a", "content": "x"});
        assert!(verdict(always, &tool("Write", &write), &write).is_ok(), "a new file is an edit too");
        let plan = tool("ExitPlanMode", &json!({"plan": "x"}));
        assert!(verdict(Reply::Approve { mode: Some("bypassPermissions".into()) }, &plan, &input).is_err());
    }

    #[test]
    fn all_edits_from_now_on_is_claude_codes_accept_edits() {
        let input = json!({"file_path": "/a", "old_string": "x", "new_string": "y"});
        let reply = Reply::AllowAlways { scope: "edits".into() };
        let verdict = verdict(reply, &tool("Edit", &input), &input).unwrap();
        assert_eq!(verdict.updated_permissions.unwrap()[0]["mode"], "acceptEdits");
        assert_eq!(verdict.updated_input, None, "the edit runs as Claude asked it");
    }

    #[test]
    fn any_call_can_put_the_session_in_auto() {
        let input = json!({"command": "ls"});
        let reply = Reply::AllowAlways { scope: "auto".into() };
        let verdict = verdict(reply, &tool("Bash", &input), &input).unwrap();
        assert_eq!(verdict.decision, DesktopDecision::Allow);
        assert_eq!(
            verdict.updated_permissions.unwrap(),
            json!([{"type": "setMode", "mode": "auto", "destination": "session"}])
        );
        let questions = json!({"questions": []});
        let auto = Reply::AllowAlways { scope: "auto".into() };
        assert!(super::verdict(auto, &tool("AskUserQuestion", &questions), &questions).is_err());
    }

    #[test]
    fn passing_it_on_leaves_it_to_the_window_on_the_mac() {
        let input = json!({"command": "ls"});
        assert_eq!(verdict(Reply::Pass, &tool("Bash", &input), &input).unwrap().decision, DesktopDecision::Ask);
    }
}
