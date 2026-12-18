//! A Desktop started normally keeps its App Server on private pipes. Its writer lock and
//! unfinished turn identify live work. Codex persists the queue across servers and the
//! writer drains it after a successful turn. Never resume that thread to deliver a message.

use std::fs::{File, TryLockError};
use std::path::Path;

use aeon_proto::HeldMessage;

use super::*;

fn has_writer(dir: &Path, id: &str) -> bool {
    if id.len() != 36 || !id.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-') {
        return false;
    }
    // A crash can leave the file behind. Only a conflicting lock counts. Never
    // create a file, wait for a lock, or retain one while talking to the server.
    File::open(dir.join(format!("{id}.lock")))
        .is_ok_and(|file| matches!(file.try_lock_shared(), Err(TryLockError::WouldBlock)))
}

/// The reader marks an unfinished turn interrupted because it has no local runner.
/// A real interrupt has a completion time, even while Desktop keeps the lock.
fn unfinished(turn: &Value) -> bool {
    matches!(turn["status"].as_str(), Some("interrupted" | "inProgress"))
        && turn["completedAt"].is_null()
        && turn["durationMs"].is_null()
}

pub(super) fn held(item: &Value) -> Option<HeldMessage> {
    // Only messages sent via Aeon can be edited here. Other clients' drafts
    // may contain structured inputs that a phone cannot round-trip.
    let (at, id) = item["clientUserMessageId"].as_str()?.strip_prefix("aeon:")?.split_once(':')?;
    Some(HeldMessage { id: id.into(), at: at.parse().ok()?, text: string(&item["input"][0]["text"])?, now: false })
}

impl Session {
    pub(super) fn external(&self) -> bool {
        self.info.state.external_queue.is_some()
    }

    pub(super) fn record(&self, log: &mut Timeline, turn: &Value) {
        if self.external_turn.as_deref().is_some_and(|id| turn["id"] == id) && unfinished(turn) {
            let mut live = turn.clone();
            live["status"] = json!("inProgress");
            log.turn(&live);
        } else {
            log.turn(turn);
        }
    }
}

impl Host {
    pub(super) async fn submissions(&mut self, id: &str) -> Result<Vec<Value>> {
        self.rpc.pages("thread/queue/list", json!({"threadId":id,"limit":100})).await
    }

    pub(super) async fn observe(&mut self, id: &str) -> Result<()> {
        let s = self.sessions.get(id).context("unknown Codex thread")?;
        if s.attached || s.loaded {
            return Ok(());
        }
        let locked = self.writer_dir.as_deref().is_some_and(|dir| has_writer(dir, id));
        if !locked && !s.external() {
            return Ok(());
        }
        let mut turn = None;
        let mut since = None;
        if locked {
            let page =
                self.rpc.call("thread/turns/list", json!({"threadId":id,"sortDirection":"desc","limit":1})).await?;
            let last = &page["data"][0];
            if unfinished(last) {
                turn = string(&last["id"]);
                since = last["startedAt"].as_u64().map(|t| t.saturating_mul(1000));
            }
        }
        let following = self.follows.values().any(|v| v == id);
        let queue = if following || s.info.state.external_queue.as_ref().is_some_and(|q| !q.is_empty()) {
            self.submissions(id).await?
        } else {
            vec![]
        };
        let s = self.sessions.get_mut(id).unwrap();
        if s.external_turn != turn {
            s.clear_controls();
        }
        s.external_turn = turn;
        s.info.state.busy = s.external_turn.is_some();
        s.info.state.busy_since_ms = since;
        s.update_queue(locked, &queue);
        if s.external() {
            s.info.state.settings = None;
        } else {
            s.settings();
        }
        if following && s.external_turn.is_some() {
            self.check_controls(id, false).await;
        }
        Ok(())
    }

    pub(super) async fn sync_external(&mut self, id: &str) -> Result<()> {
        let before = self.sessions.get(id).context("unknown Codex thread")?.info.state.clone();
        self.observe(id).await?;
        if before != self.sessions[id].info.state {
            self.state(id).await?;
        }
        Ok(())
    }

    pub(super) async fn enqueue(&mut self, id: &str, message: &str, text: &str) -> Result<()> {
        ensure!(
            self.writer_dir.as_deref().is_some_and(|dir| has_writer(dir, id)),
            "Codex closed the thread before the message could be queued"
        );
        if let Some(previous) =
            self.sessions[id].info.state.external_queue.as_ref().and_then(|q| q.iter().find(|m| m.id == message))
        {
            ensure!(previous.text == text, "a different message is already queued with this id");
            return Ok(());
        }
        let at = now_ms();
        let result = self
            .rpc
            .call(
                "thread/queue/add",
                json!({
                    "threadId":id,"clientUserMessageId":format!("aeon:{at}:{message}"),
                    "input":timeline::input(text, &self.uploads)
                }),
            )
            .await?;
        let item = held(&result["queuedSubmission"]).context("missing queued Codex message")?;
        self.sessions.get_mut(id).unwrap().info.state.external_queue.as_mut().unwrap().push(item);
        self.state(id).await
    }

    pub(super) async fn change_submission(&mut self, id: &str, message: &str, action: QueueAction) -> Result<()> {
        if matches!(action, QueueAction::Steer) {
            return self.steer_external(id, message).await;
        }
        let entry = self
            .submissions(id)
            .await?
            .into_iter()
            .find(|item| held(item).is_some_and(|m| m.id == message))
            .context("message no longer queued")?;
        let key = string(&entry["id"]).context("missing Codex submission id")?;
        let mut params = json!({"threadId":id,"queuedSubmissionId":key});
        if let QueueAction::Edit { text } = action {
            params["input"] = json!(timeline::input(&text, &self.uploads));
            self.rpc.call("thread/queue/update", params).await?;
        } else {
            let result = self.rpc.call("thread/queue/delete", params).await?;
            ensure!(result["deleted"] == true, "message no longer queued");
        }
        // The mutation succeeded even if a read races the writer consuming the queue.
        let _ = self.sync_external(id).await;
        Ok(())
    }
}
