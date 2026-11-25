//! The account's subscription limits as Claude last saw them: the five-hour and the weekly window,
//! each with how much of it is used and when it resets. They come with Claude's own requests, so
//! nothing is asked of the API for them: from the `rate_limit_event` of the runs this daemon starts,
//! and from the cc-remote mod in each session open on the Mac. The latest reading wins; phones
//! watching the session list get each new one.

use cc_remote_proto::LimitWindow;
use serde_json::Value;
use tokio::sync::watch;

use crate::store::now_ms;

/// What phones are told: the windows, and when they were read.
#[derive(Clone, Debug, PartialEq)]
pub struct Reading {
    pub windows: Vec<LimitWindow>,
    pub observed_at_ms: u64,
}

pub struct Limits {
    tx: watch::Sender<Option<Reading>>,
}

impl Default for Limits {
    fn default() -> Self {
        Self { tx: watch::channel(None).0 }
    }
}

impl Limits {
    pub fn subscribe(&self) -> watch::Receiver<Option<Reading>> {
        self.tx.subscribe()
    }

    /// A new reading; phones hear of it only when a figure moved.
    pub fn observe(&self, mut windows: Vec<LimitWindow>) {
        if windows.is_empty() {
            return;
        }
        windows.sort_by(|a, b| a.kind.cmp(&b.kind));
        self.tx.send_if_modified(|current| {
            let moved = current.as_ref().is_none_or(|r| r.windows != windows);
            *current = Some(Reading { windows, observed_at_ms: now_ms() });
            moved
        });
    }

    /// A `rate_limit_event` from the Claude Code CLI:
    /// `{"rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.14,"resetsAt":1795619400}}}}`.
    pub fn observe_run_event(&self, event: &Value) {
        let Some(windows) = event.pointer("/rate_limit_info/unifiedWindows").and_then(Value::as_object) else { return };
        let windows = windows
            .iter()
            .filter_map(|(kind, w)| {
                let used = w.get("utilization")?.as_f64()?;
                Some(LimitWindow {
                    kind: kind.clone(),
                    used_percent: (used * 1000.0).round() / 10.0,
                    resets_at_ms: w.get("resetsAt").and_then(Value::as_u64).map(|s| s * 1000),
                })
            })
            .collect();
        self.observe(windows);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_the_cli_event_and_tells_only_of_moves() {
        let limits = Limits::default();
        let mut rx = limits.subscribe();
        let event = json!({"type": "rate_limit_event", "rate_limit_info": {"unifiedWindows": {
            "seven_day": {"utilization": 0.27, "resetsAt": 1796122800u64},
            "five_hour": {"utilization": 0.14, "resetsAt": 1795619400u64},
        }}});
        limits.observe_run_event(&event);
        assert!(rx.has_changed().unwrap());
        let reading = rx.borrow_and_update().clone().unwrap();
        assert_eq!(reading.windows[0].kind, "five_hour");
        assert_eq!(reading.windows[0].used_percent, 14.0);
        assert_eq!(reading.windows[0].resets_at_ms, Some(1_795_619_400_000));
        assert_eq!(reading.windows[1].used_percent, 27.0);
        limits.observe_run_event(&event);
        assert!(!rx.has_changed().unwrap(), "the same figures are no news");
    }
}
