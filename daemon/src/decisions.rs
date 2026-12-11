//! The decisions Claude waits on across the sessions, for a client that follows them all
//! (`WatchSessions` with `decisions`) without watching each session: a desktop client's list of
//! what needs the person, and its notifications with Allow and Deny.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use aeon_proto::{Decision, DecisionKey, Holder, Response};

use crate::desktop::PermissionAsk;
use crate::index::Index;
use crate::server::Daemon;

/// What waits now, without the sessions' names: the sessions open on the Mac, then the daemon's
/// runs, filtered by the daemon's enabled harnesses.
pub fn waiting(daemon: &Daemon) -> Vec<(String, PermissionAsk, Holder)> {
    let mut asks: Vec<_> = daemon
        .desktop
        .waiting()
        .into_iter()
        .filter(|(session, _)| match daemon.hosted.any_agent_of(session) {
            Some(agent) => daemon.policy.enabled(&agent),
            None => daemon.policy.enabled(crate::agents::claude::ID),
        })
        .map(|(session, ask)| (session, ask, Holder::Desktop))
        .collect();
    if daemon.policy.enabled(crate::agents::claude::ID) {
        let runs: Vec<_> =
            daemon.running.lock().unwrap().iter().map(|(id, run)| (id.clone(), run.asks.clone())).collect();
        for (session, run) in runs {
            asks.extend(run.lock().unwrap().iter().map(|ask| (session.clone(), ask.clone(), Holder::Run)));
        }
    }
    asks
}

/// The decisions with their sessions' names, the oldest first. Blocking: the names come from the
/// transcripts.
pub fn named(projects: &Path, index: &Index, asks: Vec<(String, PermissionAsk, Holder)>) -> Vec<Decision> {
    let mut titles: HashMap<String, Option<String>> = HashMap::new();
    let mut decisions: Vec<Decision> = asks
        .into_iter()
        .map(|(session, ask, held_by)| {
            let title =
                titles.entry(session.clone()).or_insert_with(|| crate::push::session_title(projects, index, &session));
            Decision {
                title: title.clone(),
                agent: None,
                ask: Some(ask.ask),
                tool: Some(ask.tool),
                session_id: session,
                request_id: ask.request_id,
                tool_name: ask.tool_name,
                input: ask.input,
                tool_use_id: ask.tool_use_id,
                description: ask.description,
                held_by,
                asked_at_ms: ask.asked_at_ms,
            }
        })
        .collect();
    decisions.sort_by_key(|d| d.asked_at_ms);
    decisions
}

fn key(decision: &Decision) -> DecisionKey {
    DecisionKey { session_id: decision.session_id.clone(), request_id: decision.request_id.clone() }
}

/// What a client has been told waits.
#[derive(Default)]
pub struct Sent {
    told: HashSet<DecisionKey>,
    first: bool,
}

impl Sent {
    /// What to tell the client of what waits now: the decisions it hasn't heard of, and those
    /// that no longer wait. The first frame tells everything, even nothing; later ones only news.
    pub fn news(&mut self, now: Vec<Decision>) -> Option<Response> {
        let keys: HashSet<DecisionKey> = now.iter().map(key).collect();
        let waiting: Vec<Decision> = now.into_iter().filter(|d| !self.told.contains(&key(d))).collect();
        let mut settled: Vec<DecisionKey> = self.told.difference(&keys).cloned().collect();
        settled.sort_by(|a, b| (&a.session_id, &a.request_id).cmp(&(&b.session_id, &b.request_id)));
        self.told = keys;
        let first = !std::mem::replace(&mut self.first, true);
        (first || !waiting.is_empty() || !settled.is_empty()).then_some(Response::Decisions { waiting, settled })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decision(session: &str, request: &str, at: u64) -> Decision {
        Decision {
            session_id: session.into(),
            request_id: request.into(),
            tool_name: "Bash".into(),
            input: serde_json::json!({"command": "ls"}),
            tool_use_id: None,
            description: None,
            tool: None,
            ask: None,
            title: None,
            agent: None,
            held_by: Holder::Run,
            asked_at_ms: at,
        }
    }

    fn told(response: Option<Response>) -> (Vec<String>, Vec<String>) {
        let Some(Response::Decisions { waiting, settled }) = response else { panic!("no frame") };
        (
            waiting.iter().map(|d| format!("{}/{}", d.session_id, d.request_id)).collect(),
            settled.iter().map(|k| format!("{}/{}", k.session_id, k.request_id)).collect(),
        )
    }

    #[test]
    fn each_decision_is_told_once_and_settled_once() {
        let mut sent = Sent::default();
        // The first frame comes with nothing waiting: it says the daemon follows decisions.
        assert_eq!(told(sent.news(vec![])), (vec![], vec![]));
        assert!(sent.news(vec![]).is_none(), "nothing changed");

        assert_eq!(told(sent.news(vec![decision("a", "r1", 1)])), (vec!["a/r1".into()], vec![]));
        assert!(sent.news(vec![decision("a", "r1", 1)]).is_none(), "already told");
        // The same request id in another session is another decision.
        assert_eq!(
            told(sent.news(vec![decision("a", "r1", 1), decision("b", "r1", 2)])),
            (vec!["b/r1".into()], vec![])
        );
        assert_eq!(told(sent.news(vec![decision("b", "r1", 2)])), (vec![], vec!["a/r1".into()]));
        assert_eq!(told(sent.news(vec![])), (vec![], vec!["b/r1".into()]));
    }
}
