//! Decisions an agent waits on, as a client shows and answers them whatever the agent.
//!
//! An agent's adapter says what a decision is and which replies the agent takes ([`Ask`], on
//! `Response::PermissionRequest` and `Decision`); a client offers only those, and answers with a
//! [`Reply`] (`Request::Reply`), which the adapter puts in the agent's own terms. What a call
//! wants to do is the request's `tool`, as the timeline tells of calls.

use serde::{Deserialize, Serialize};

/// What a decision is, and the replies its agent takes.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Ask {
    pub kind: AskKind,
    /// The replies the agent takes, besides leaving it to the agent's own window (`Reply::Pass`),
    /// which depends on where it waits.
    pub offers: Vec<Offer>,
}

impl Ask {
    /// Whether the agent takes this reply: one of the offers, in its terms (a note on a denial
    /// only where the denial takes one, a plan's mode among those offered), or `Pass`.
    pub fn takes(&self, reply: &Reply) -> bool {
        self.offers.iter().any(|offer| match (offer, reply) {
            (Offer::Allow, Reply::Allow)
            | (Offer::Answers, Reply::Answers { .. })
            | (Offer::Revise, Reply::Revise { .. }) => true,
            (Offer::AllowAlways { scope }, Reply::AllowAlways { scope: asked }) => scope == asked,
            (Offer::Deny { note }, Reply::Deny { message }) => *note || message.is_none(),
            (Offer::Approve { modes }, Reply::Approve { mode }) => mode.as_ref().is_none_or(|m| modes.contains(m)),
            _ => false,
        }) || *reply == Reply::Pass
    }
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum AskKind {
    /// May the call run.
    Permission,
    /// The agent's questions to the person (the call's `ToolKind::Question`).
    Questions,
    /// May the agent go ahead with its plan (`ToolKind::Plan`).
    Plan,
    /// A kind this client doesn't know: it leaves the decision to the agent's own window.
    #[serde(other)]
    Unknown,
}

/// A reply an agent takes to a decision.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Offer {
    /// The call runs, this once.
    Allow,
    /// The call runs, and so do the calls of `scope` from now on without asking: `edits`, the
    /// session's file edits; `auto`, what the agent's mode that decides by itself lets through.
    AllowAlways { scope: String },
    /// The call doesn't run; with `note`, the agent reads why (`Reply::Deny`'s `message`).
    Deny {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        note: bool,
    },
    /// The answers to the questions (`Reply::Answers`).
    Answers,
    /// The plan goes ahead, in one of `modes`, the agent's own names of its permission modes;
    /// in the session's mode when there are none.
    Approve {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        modes: Vec<String>,
    },
    /// The agent revises the plan, told what to change (`Reply::Revise`).
    Revise,
    /// A reply this client doesn't know.
    #[serde(other)]
    Unknown,
}

/// A person's reply to a decision (`Request::Reply`): one of its `Ask::offers`, or `Pass`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Reply {
    Allow,
    AllowAlways {
        scope: String,
    },
    Deny {
        /// What the agent reads of it, in the person's words.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        message: Option<String>,
    },
    Answers {
        answers: Vec<QuestionReply>,
    },
    Approve {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mode: Option<String>,
    },
    Revise {
        /// What to change, as the agent reads it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        message: Option<String>,
    },
    /// Leaves it to the person at the agent's own window on the computer, which shows it there.
    Pass,
}

/// The person's answer to one of the agent's questions; a question left without one isn't there.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct QuestionReply {
    /// The question's words, as the agent asked it.
    pub question: String,
    /// The labels of the options picked, in their order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub picked: Vec<String>,
    /// What the person wrote in place of, or besides, the options.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn an_older_client_reads_what_it_doesnt_know_as_unknown() {
        let ask: Ask = serde_json::from_value(json!({
            "kind": "vote",
            "offers": [{"type": "allow"}, {"type": "allow_with_budget", "tokens": 5}],
        }))
        .unwrap();
        assert_eq!(ask, Ask { kind: AskKind::Unknown, offers: vec![Offer::Allow, Offer::Unknown] });
    }

    #[test]
    fn an_agent_takes_only_what_it_offers() {
        let permission = Ask { kind: AskKind::Permission, offers: vec![Offer::Allow, Offer::Deny { note: false }] };
        assert!(permission.takes(&Reply::Allow));
        assert!(permission.takes(&Reply::Deny { message: None }));
        assert!(permission.takes(&Reply::Pass), "the agent's window takes any decision");
        assert!(!permission.takes(&Reply::Deny { message: Some("not there".into()) }), "the denial takes no note");
        assert!(!permission.takes(&Reply::AllowAlways { scope: "edits".into() }));
        let plan =
            Ask { kind: AskKind::Plan, offers: vec![Offer::Approve { modes: vec!["auto".into()] }, Offer::Revise] };
        assert!(plan.takes(&Reply::Approve { mode: Some("auto".into()) }));
        assert!(plan.takes(&Reply::Approve { mode: None }));
        assert!(!plan.takes(&Reply::Approve { mode: Some("bypassPermissions".into()) }));
        assert!(plan.takes(&Reply::Revise { message: Some("shorter".into()) }));
    }

    #[test]
    fn a_reply_leaves_out_what_it_doesnt_say() {
        let reply = Reply::Answers {
            answers: vec![QuestionReply { question: "Which?".into(), picked: vec!["A".into()], text: None }],
        };
        assert_eq!(
            serde_json::to_value(&reply).unwrap(),
            json!({"type": "answers", "answers": [{"question": "Which?", "picked": ["A"]}]})
        );
        assert_eq!(serde_json::to_value(Reply::Deny { message: None }).unwrap(), json!({"type": "deny"}));
    }
}
