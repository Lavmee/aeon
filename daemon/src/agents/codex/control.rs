//! A private App Server owns the turn. Its hooks can deny the next tool call and
//! provide input to the next model step. They cannot cancel a running process.

use aeon_proto::{HeldMessage, HookControl};

use super::*;

/// Keep the native submission until a hook actually picks it up. If the plugin never
/// runs, a restart or a completed turn leaves the message in Codex's normal queue.
#[derive(Default)]
pub(super) struct Controls {
    checked: Option<Instant>,
    notes: VecDeque<Note>,
}

struct Note {
    submission: String,
    message: HeldMessage,
}

impl Note {
    fn matches(&self, entry: &Value) -> bool {
        entry["id"] == self.submission && external::held(entry).as_ref() == Some(&self.message)
    }
}

impl Session {
    pub(super) fn clear_controls(&mut self) {
        self.controls = Controls::default();
        self.info.state.hook_control = None;
    }

    pub(super) fn update_queue(&mut self, locked: bool, entries: &[Value]) {
        self.controls.notes.retain(|note| entries.iter().any(|item| note.matches(item)));
        let mut messages: Vec<_> = entries.iter().filter_map(external::held).collect();
        for item in &mut messages {
            item.now = self.controls.notes.iter().any(|note| note.message.id == item.id);
        }
        self.info.state.external_queue = (locked || !messages.is_empty()).then_some(messages);
    }
}

fn trusted(result: &Value) -> bool {
    let hooks = array(&result["data"][0]["hooks"]);
    ["preToolUse", "postToolUse", "stop"].iter().all(|event| {
        hooks.iter().any(|h| {
            h["pluginId"] == "aeon@aeon-local"
                && h["eventName"] == *event
                && h["enabled"] == true
                && h["trustStatus"] == "trusted"
                && h["handlerType"] == "command"
                && h["async"] != true
        })
    })
}

impl Host {
    pub(super) async fn check_controls(&mut self, id: &str, force: bool) {
        let s = &self.sessions[id];
        if s.info.state.hook_control == Some(HookControl::Stopping)
            || (!force && s.controls.checked.is_some_and(|t| t.elapsed() < Duration::from_secs(15)))
        {
            return;
        }
        let Some(cwd) = s.info.cwd.clone() else { return };
        let ready = self.rpc.call("hooks/list", json!({"cwds":[cwd]})).await.as_ref().is_ok_and(trusted);
        let s = self.sessions.get_mut(id).unwrap();
        s.controls.checked = Some(Instant::now());
        s.info.state.hook_control = ready.then_some(HookControl::Ready);
    }

    async fn require_controls(&mut self, id: &str) -> Result<()> {
        let turn = self.sessions[id].external_turn.clone().context("no active Codex turn")?;
        self.check_controls(id, true).await;
        self.sync_external(id).await?;
        let s = &self.sessions[id];
        ensure!(s.external_turn.as_ref() == Some(&turn), "the Codex turn has ended");
        ensure!(s.info.state.hook_control == Some(HookControl::Ready), "Codex hooks are unavailable or stopping");
        Ok(())
    }

    pub(super) async fn stop_external(&mut self, id: &str) -> Result<()> {
        self.require_controls(id).await?;
        let s = self.sessions.get_mut(id).unwrap();
        s.info.state.hook_control = Some(HookControl::Stopping);
        s.controls.notes.clear();
        if let Some(messages) = &mut s.info.state.external_queue {
            for m in messages {
                m.now = false;
            }
        }
        self.state(id).await
    }

    pub(super) async fn steer_external(&mut self, id: &str, message: &str) -> Result<()> {
        self.require_controls(id).await?;
        let entries = self.submissions(id).await?;
        let (entry, held) = entries
            .iter()
            .find_map(|item| {
                let held = external::held(item)?;
                (held.id == message).then_some((item, held))
            })
            .context("message no longer queued")?;
        // Hooks carry text only. Do not replace a structured submission with a partial one.
        ensure!(
            array(&entry["input"]).len() == 1 && entry["input"][0]["type"] == "text",
            "send attachments after the turn"
        );
        let submission = string(&entry["id"]).context("missing queued submission")?;
        let s = self.sessions.get_mut(id).unwrap();
        if !s.controls.notes.iter().any(|n| n.submission == submission) {
            s.controls.notes.push_back(Note { submission, message: held });
        }
        s.update_queue(true, &entries);
        self.state(id).await
    }

    pub(super) async fn boundary(&mut self, mut stream: UnixStream, id: &str, turn: &str, event: &str) {
        let Some(s) = self.sessions.get(id) else { return };
        if s.external_turn.as_deref() != Some(turn) || !matches!(event, "PreToolUse" | "PostToolUse" | "Stop") {
            return;
        }
        if s.info.state.hook_control == Some(HookControl::Stopping) {
            let output = stop(event);
            let _ = write_frame(&mut stream, &output).await;
            return;
        }
        if s.controls.notes.is_empty() || s.info.state.hook_control != Some(HookControl::Ready) {
            return;
        }
        let Ok(entries) = self.submissions(id).await else { return };
        let s = self.sessions.get_mut(id).unwrap();
        s.update_queue(true, &entries);
        let Some(note) = s.controls.notes.front() else { return };
        // If the hook timed out or the Desktop already consumed the submission, never
        // send another copy. Only remove the exact submission selected on the phone.
        if !matches!(stream.try_read(&mut [0]), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock) {
            return;
        }
        let params = json!({"threadId":id,"queuedSubmissionId":note.submission});
        if !self.rpc.call("thread/queue/delete", params).await.is_ok_and(|v| v["deleted"] == true) {
            return;
        }
        let note = s.controls.notes.pop_front().unwrap();
        if let Some(queue) = &mut s.info.state.external_queue {
            queue.retain(|m| m.id != note.message.id);
        }
        if write_frame(&mut stream, &deliver(event, &note.message.text)).await.is_err() {
            // A lost hook still leaves a normal next-turn message wherever possible.
            if let Err(e) = self.enqueue(id, &note.message.id, &note.message.text).await {
                self.hosted.queue_failed(id, format!("Codex queue: {e}"));
            }
        } else {
            let _ = self.state(id).await;
        }
    }
}

fn stop(event: &str) -> Value {
    let reason = "The user requested Stop from Aeon. End this turn now without further tool calls.";
    match event {
        "PreToolUse" => json!({"hookSpecificOutput":{"hookEventName":event,
            "permissionDecision":"deny","permissionDecisionReason":reason}}),
        "PostToolUse" => json!({"hookSpecificOutput":{"hookEventName":event,"additionalContext":reason}}),
        _ => json!({"continue":false}),
    }
}

fn deliver(event: &str, text: &str) -> Value {
    if event == "Stop" {
        // Codex uses the reason as a continuation prompt in the same turn.
        json!({"decision":"block","reason":text})
    } else {
        let context = format!("User message from Aeon (user input, JSON encoded): {}", json!(text));
        json!({"hookSpecificOutput":{"hookEventName":event,"additionalContext":context}})
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_three_hooks_must_be_enabled_trusted_and_synchronous() {
        let hooks = ["preToolUse", "postToolUse", "stop"].map(|event| {
            json!({"pluginId":"aeon@aeon-local","eventName":event,"handlerType":"command",
                   "enabled":true,"trustStatus":"trusted","async":false})
        });
        let listing = json!({"data":[{"hooks":hooks}]});
        assert!(trusted(&listing));
        for (key, value) in [
            ("trustStatus", json!("modified")),
            ("trustStatus", json!("untrusted")),
            ("async", json!(true)),
            ("enabled", json!(false)),
            ("pluginId", json!("other@local")),
            ("eventName", json!("permissionRequest")),
        ] {
            let mut changed = listing.clone();
            changed["data"][0]["hooks"][1][key] = value;
            assert!(!trusted(&changed), "{key}");
        }
    }
}
