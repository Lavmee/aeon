//! The agents a daemon serves sessions of, and what each offers a client to pick: its permission
//! modes here (`Response::Agents`), its models and slash commands by the agent's id
//! (`Request::ListModels`, `Request::ListCommands`). A session or request that names no agent is
//! the daemon's first one's, Claude Code: a daemon from before agents served no other.

use serde::{Deserialize, Serialize};

/// An agent the daemon serves sessions of.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct AgentInfo {
    /// What sessions and requests name it by: `claude`.
    pub id: String,
    /// What a client calls it: `Claude`.
    pub name: String,
    /// The product it comes in, which tags and tabs name where the texts name the agent:
    /// `Claude Code`. None when it is the agent's name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub product: Option<String>,
    /// The product's name where there is room only for a few letters: `CC`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub short: Option<String>,
    /// Its permission modes, in the order its own menu lists them.
    pub modes: Vec<AgentMode>,
    /// A session open in the agent's own window can be put in a mode of higher rank from a
    /// client. Claude's desktop app lets a session only lower its own: higher, it asks the person
    /// at the Mac.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub raises_open: bool,
    /// Its sessions run in workspaces of its own rather than in any folder, and a client calls
    /// them so where it would say folders: DeepSeek Harness keeps a registry of its workspaces.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub workspaces: bool,
    /// The mode a new session starts in when it names none, as the agent is set up; none when
    /// the agent doesn't say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_mode: Option<String>,
}

/// A permission mode of an agent: how much it does without asking.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct AgentMode {
    /// What the agent takes: `acceptEdits`.
    pub id: String,
    /// What it is, for a client to name it in its own words.
    pub kind: ModeKind,
    /// The agent's own name for it, for a kind a client doesn't know.
    pub title: String,
    /// The agent's line on what it does, for a kind a client doesn't know.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// How much it does without asking, from 0. None for a mode outside that order: a session
    /// open in the agent's window doesn't move to it or from it from a client.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rank: Option<u32>,
    /// A client offers it to pick; one that isn't, it only names (a mode set at the agent's own
    /// window).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub offered: bool,
}

/// What a permission mode is.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ModeKind {
    /// It only explores and proposes a plan.
    Plan,
    /// It asks before edits and commands.
    Ask,
    /// It edits without asking, and asks before commands.
    AcceptEdits,
    /// It decides what is safe and asks only about risky actions.
    Auto,
    /// It asks about nothing.
    Bypass,
    /// It refuses what isn't allowed in advance, without asking.
    DontAsk,
    /// A kind this client doesn't know: it names the mode by its `title`.
    #[serde(other)]
    Other,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_mode_of_a_kind_a_client_doesnt_know_is_named_by_the_agent() {
        let mode: AgentMode =
            serde_json::from_str(r#"{"id":"yolo","kind":"full_trust","title":"YOLO","description":"No questions"}"#)
                .unwrap();
        assert_eq!(mode.kind, ModeKind::Other);
        assert_eq!((mode.title.as_str(), mode.rank, mode.offered), ("YOLO", None, false));
    }

    #[test]
    fn an_agent_leaves_out_what_it_doesnt_say() {
        let agent = AgentInfo {
            id: "claude".into(),
            name: "Claude".into(),
            product: None,
            short: None,
            modes: vec![AgentMode {
                id: "acceptEdits".into(),
                kind: ModeKind::AcceptEdits,
                title: "Accept Edits".into(),
                description: None,
                rank: Some(2),
                offered: true,
            }],
            raises_open: false,
            workspaces: false,
            default_mode: None,
        };
        assert_eq!(
            serde_json::to_value(&agent).unwrap(),
            serde_json::json!({"id": "claude", "name": "Claude", "modes": [
                {"id": "acceptEdits", "kind": "accept_edits", "title": "Accept Edits", "rank": 2, "offered": true},
            ]})
        );
    }
}
