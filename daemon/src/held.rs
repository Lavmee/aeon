//! Phones' messages to a run of this daemon's that wait for its turn to end. Written to Claude at
//! once, a message would reach it within the turn; held here, it goes once the turn ends, a turn
//! of its own, and until then the phone may take it back or change it
//! (`Request::WithdrawMessage`, `Request::EditMessage`). The run takes them one per turn.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;

#[derive(Default)]
pub struct Held {
    /// By session: the messages in the order they came, each with the phone's id for it.
    sessions: Mutex<HashMap<String, VecDeque<(String, String)>>>,
}

impl Held {
    pub fn push(&self, session: &str, id: String, text: String) {
        self.sessions.lock().unwrap().entry(session.to_string()).or_default().push_back((id, text));
    }

    /// The next message for Claude, now that its turn ended: the phone's id for it, and its words.
    pub fn pop(&self, session: &str) -> Option<(String, String)> {
        let mut sessions = self.sessions.lock().unwrap();
        let queue = sessions.get_mut(session)?;
        let next = queue.pop_front()?;
        if queue.is_empty() {
            sessions.remove(session);
        }
        Some(next)
    }

    /// False when it isn't waiting here: Claude has it, or it never was.
    pub fn withdraw(&self, session: &str, id: &str) -> bool {
        let mut sessions = self.sessions.lock().unwrap();
        let Some(queue) = sessions.get_mut(session) else { return false };
        let before = queue.len();
        queue.retain(|(held, _)| held != id);
        let taken = queue.len() != before;
        if queue.is_empty() {
            sessions.remove(session);
        }
        taken
    }

    pub fn edit(&self, session: &str, id: &str, text: &str) -> bool {
        let mut sessions = self.sessions.lock().unwrap();
        let Some((_, words)) = sessions.get_mut(session).and_then(|q| q.iter_mut().find(|(held, _)| held == id)) else {
            return false;
        };
        *words = text.to_string();
        true
    }

    /// The message waits here for the run's turn to end.
    pub fn contains(&self, session: &str, id: &str) -> bool {
        self.sessions.lock().unwrap().get(session).is_some_and(|q| q.iter().any(|(held, _)| held == id))
    }

    /// No message waits for any run.
    pub fn is_empty(&self) -> bool {
        self.sessions.lock().unwrap().is_empty()
    }

    /// The run is over: what still waited won't reach Claude.
    pub fn clear(&self, session: &str) {
        self.sessions.lock().unwrap().remove(session);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages_go_in_order_unless_taken_back_or_changed() {
        let held = Held::default();
        held.push("s", "a".into(), "first".into());
        held.push("s", "b".into(), "second".into());
        held.push("s", "c".into(), "third".into());
        assert!(held.withdraw("s", "b"));
        assert!(!held.withdraw("s", "b"));
        assert!(held.edit("s", "c", "third, better"));
        assert_eq!(held.pop("s"), Some(("a".into(), "first".into())));
        assert!(!held.withdraw("s", "a"), "Claude has it");
        assert_eq!(held.pop("s"), Some(("c".into(), "third, better".into())));
        assert!(held.pop("s").is_none());
        assert!(held.sessions.lock().unwrap().is_empty(), "an emptied queue goes");
    }
}
