//! What a run tells its client of the agent at work, in the same terms for every agent: a turn
//! begins and ends, the agent thinks, compacts the conversation, leaves work in the background.
//! What it says and does is in the session's timeline (`Subscribe`), not here.

use serde::{Deserialize, Serialize};

/// An event of a run (`Response::RunEvent`), for a client that asked for them
/// (`Request::Run::events`).
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RunEvent {
    /// The agent is up in the session: for a new one, the first time a client hears its id.
    Started { session_id: String },
    /// A turn began while none ran: on a message, or the agent's own as work it left in the
    /// background ended. The run's first turn, and one a message that waited begins
    /// (`Response::MessageSent`), aren't told.
    TurnStarted,
    /// The agent began a thought in its main thread.
    ThinkingStarted,
    /// More words of the thought under way.
    Thinking { text: String },
    /// The thought under way is over: the timeline has it.
    ThinkingEnded,
    /// The agent's tasks under way, all of them, on every change, and to a client that takes the
    /// run over. Those left in the background keep the run going between turns, and the agent
    /// takes a turn of its own as each ends.
    Tasks { tasks: Vec<RunTask> },
    /// The agent compacts the conversation, since `since_ms` (ms since the epoch); `None` once it
    /// is done. A client that takes the run over midway is told too.
    Compacting {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        since_ms: Option<u64>,
    },
    /// A turn ended.
    TurnEnded {
        outcome: TurnOutcome,
        /// What the agent said of its failure, when it said something.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        duration_ms: Option<u64>,
        /// The model's requests in the turn.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        steps: Option<u32>,
        /// How far the turn moved the subscription's five-hour limit, in percent, when it moved
        /// it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        limit_share: Option<f64>,
        /// What the whole session has cost from its start, at the API's prices; only for an
        /// account without limits, which pays by it. It is not the turn's price.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        session_cost_usd: Option<f64>,
        /// The session's next line as the turn ended: the turn's end goes before it. The
        /// timeline may bring the turn's last records after this event.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_line: Option<u64>,
    },
    /// An event this client doesn't know.
    #[serde(other)]
    Unknown,
}

/// A task of the agent's under way: a command or an agent it may leave in the background.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct RunTask {
    pub id: String,
    /// What it does, as the agent put it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

/// How a turn ended.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TurnOutcome {
    Done,
    /// Someone stopped it.
    Stopped,
    /// It took as many steps as the agent may take in one turn.
    StepLimit,
    Failed,
    /// An outcome this client doesn't know.
    #[serde(other)]
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_older_client_reads_what_it_doesnt_know_as_unknown() {
        let event: RunEvent = serde_json::from_str(r#"{"type":"focus_moved","pane":"left"}"#).unwrap();
        assert_eq!(event, RunEvent::Unknown);
        let ended: RunEvent = serde_json::from_str(r#"{"type":"turn_ended","outcome":"paused"}"#).unwrap();
        assert!(matches!(ended, RunEvent::TurnEnded { outcome: TurnOutcome::Unknown, error: None, .. }));
    }

    #[test]
    fn an_event_leaves_out_what_it_doesnt_say() {
        let ended = RunEvent::TurnEnded {
            outcome: TurnOutcome::StepLimit,
            error: None,
            duration_ms: Some(1200),
            steps: Some(3),
            limit_share: None,
            session_cost_usd: None,
            next_line: Some(40),
        };
        assert_eq!(
            serde_json::to_string(&ended).unwrap(),
            r#"{"type":"turn_ended","outcome":"step_limit","duration_ms":1200,"steps":3,"next_line":40}"#
        );
        assert_eq!(
            serde_json::to_string(&RunEvent::Compacting { since_ms: None }).unwrap(),
            r#"{"type":"compacting"}"#
        );
    }
}
