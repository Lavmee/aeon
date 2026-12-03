//! The account's subscription limits as Claude last saw them: the five-hour and the weekly window,
//! each with how much of it is used and when it resets. They come with Claude's own requests, so
//! nothing is asked of the API for them: from the `rate_limit_event` of the runs this daemon starts,
//! and from the aeon mod in each session open on the Mac. The latest reading wins; phones
//! watching the session list get each new one. A run measures how far each of its turns moves
//! the five-hour window (`TurnShare`).

use aeon_proto::LimitWindow;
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

    /// Some limits are known: the account has a subscription.
    pub fn known(&self) -> bool {
        self.tx.borrow().is_some()
    }

    /// The five-hour window as last read, while that is recent enough to stand for now: later,
    /// other sessions' use would count as a turn's that begins now.
    pub fn fresh_five_hour(&self) -> Option<LimitWindow> {
        let reading = self.tx.borrow();
        let reading = reading.as_ref().filter(|r| now_ms().saturating_sub(r.observed_at_ms) < FRESH_MS)?;
        let window = reading.windows.iter().find(|w| w.kind == FIVE_HOUR)?;
        window.resets_at_ms.is_none_or(|resets| resets > now_ms()).then(|| window.clone())
    }
}

const FIVE_HOUR: &str = "five_hour";
/// How long a reading stands for the window's state now.
const FRESH_MS: u64 = 30 * 60_000;
/// Two readings whose windows reset this far apart are of different windows.
const SAME_WINDOW_MS: u64 = 15 * 60_000;

/// The windows in a `rate_limit_event` from the Claude Code CLI:
/// `{"rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.14,"resetsAt":1795619400}}}}`.
pub fn run_event_windows(event: &Value) -> Vec<LimitWindow> {
    let Some(windows) = event.pointer("/rate_limit_info/unifiedWindows").and_then(Value::as_object) else {
        return Vec::new();
    };
    windows
        .iter()
        .filter_map(|(kind, w)| {
            let used = w.get("utilization")?.as_f64()?;
            Some(LimitWindow {
                kind: kind.clone(),
                used_percent: (used * 1000.0).round() / 10.0,
                resets_at_ms: w.get("resetsAt").and_then(Value::as_u64).map(|s| s * 1000),
            })
        })
        .collect()
}

/// How far one turn moves the five-hour window: from the reading before it, or else its first
/// one, to its last.
#[derive(Default)]
pub struct TurnShare {
    before: Option<LimitWindow>,
    first: Option<LimitWindow>,
    last: Option<LimitWindow>,
}

impl TurnShare {
    /// A turn begins with the window as read before it, if that is known.
    pub fn begin(&mut self, before: Option<LimitWindow>) {
        *self = Self { before, ..Self::default() };
    }

    /// The next turn begins as this one ends: from this one's last reading.
    pub fn begin_next(&mut self) {
        let before = self.last.take();
        self.begin(before);
    }

    /// The windows as one of the turn's requests found them.
    pub fn read(&mut self, windows: &[LimitWindow]) {
        let Some(window) = windows.iter().find(|w| w.kind == FIVE_HOUR) else { return };
        if self.first.is_none() {
            self.first = Some(window.clone());
        }
        self.last = Some(window.clone());
    }

    /// The turn's requests read the limits: the account has a subscription.
    pub fn read_any(&self) -> bool {
        self.last.is_some()
    }

    /// In percent: `None` when the turn's requests didn't say, it didn't move the window, or the
    /// window started over meanwhile.
    pub fn share(&self) -> Option<f64> {
        let end = self.last.as_ref()?;
        let start = [&self.before, &self.first].into_iter().flatten().find(|start| same_window(start, end))?;
        let share = end.used_percent - start.used_percent;
        (share >= 0.05).then_some(share)
    }
}

/// Two readings of the same window, not one before it started over and one after.
fn same_window(a: &LimitWindow, b: &LimitWindow) -> bool {
    match (a.resets_at_ms, b.resets_at_ms) {
        (Some(a), Some(b)) => a.abs_diff(b) < SAME_WINDOW_MS,
        _ => true,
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
        limits.observe(run_event_windows(&event));
        assert!(rx.has_changed().unwrap());
        let reading = rx.borrow_and_update().clone().unwrap();
        assert_eq!(reading.windows[0].kind, "five_hour");
        assert_eq!(reading.windows[0].used_percent, 14.0);
        assert_eq!(reading.windows[0].resets_at_ms, Some(1_795_619_400_000));
        assert_eq!(reading.windows[1].used_percent, 27.0);
        limits.observe(run_event_windows(&event));
        assert!(!rx.has_changed().unwrap(), "the same figures are no news");
    }

    fn five_hour(used_percent: f64, resets_at_ms: u64) -> Vec<LimitWindow> {
        vec![LimitWindow { kind: FIVE_HOUR.into(), used_percent, resets_at_ms: Some(resets_at_ms) }]
    }

    #[test]
    fn a_turn_counts_from_the_reading_before_it() {
        let mut turn = TurnShare::default();
        turn.begin(five_hour(10.0, 1_000_000).pop());
        turn.read(&five_hour(10.5, 1_000_000));
        turn.read(&five_hour(12.0, 1_000_000));
        assert_eq!(turn.share(), Some(2.0), "what the turn's first request took counts too");
        turn.begin_next();
        turn.read(&five_hour(12.5, 1_000_000));
        assert_eq!(turn.share(), Some(0.5), "the next turn starts where this one ended");
    }

    #[test]
    fn a_turn_without_a_reading_before_it_counts_from_its_first() {
        let mut turn = TurnShare::default();
        turn.begin(None);
        assert_eq!(turn.share(), None, "its requests didn't say");
        turn.read(&five_hour(3.0, 1_000_000));
        turn.read(&five_hour(3.4, 1_000_000));
        assert!((turn.share().unwrap() - 0.4).abs() < 1e-9);
        assert!(turn.read_any());
    }

    #[test]
    fn a_window_that_started_over_says_nothing() {
        let mut turn = TurnShare::default();
        turn.begin(five_hour(90.0, 1_000_000).pop());
        turn.read(&five_hour(1.0, 1_000_000 + 5 * 3_600_000));
        assert_eq!(turn.share(), None, "the window before and the one after aren't one");
        turn.read(&five_hour(1.0, 1_000_000 + 5 * 3_600_000));
        assert_eq!(turn.share(), None, "it didn't move in the new window");
    }

    #[test]
    fn only_a_recent_reading_stands_for_now() {
        let limits = Limits::default();
        assert_eq!(limits.fresh_five_hour(), None);
        let later = now_ms() + 3_600_000;
        limits.observe(five_hour(20.0, later));
        assert_eq!(limits.fresh_five_hour().map(|w| w.used_percent), Some(20.0));
        assert!(limits.known());
        limits.observe(five_hour(20.0, now_ms() - 1));
        assert_eq!(limits.fresh_five_hour(), None, "a window that has reset stands for nothing");
    }
}
