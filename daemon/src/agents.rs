//! The agents whose sessions the daemon serves, each with its adapter: what turns the agent's own
//! record of a session into the timeline clients draw (`aeon_proto::timeline`), and what clients
//! pick from it (`aeon_proto::agent`). A client reads no agent's format; a new agent is a new
//! adapter here.

use std::collections::BTreeSet;

use aeon_proto::agent::AgentInfo;
use anyhow::{Result, bail};

use crate::store::Store;

pub mod claude;
pub mod codex;
pub mod hosted;

/// The harnesses the daemon knows by name.
pub const KNOWN: [&str; 4] = [claude::ID, "antigravity", codex::ID, "dsh"];

/// Normalizes a harness name or alias (`cc`, `agy`, `dsh`) to its canonical agent ID.
pub fn canonical(name: &str) -> Result<String> {
    let lower = name.trim().to_ascii_lowercase();
    match lower.as_str() {
        "cc" | "claude" | "claude-code" => Ok(claude::ID.to_string()),
        "agy" | "antigravity" => Ok("antigravity".to_string()),
        "codex" | "codex-desktop" => Ok(codex::ID.to_string()),
        "dsh" | "deepseek" | "deepseek-harness" => Ok("dsh".to_string()),
        _ if !lower.is_empty()
            && lower.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_') =>
        {
            Ok(lower)
        }
        _ => bail!("unknown agent {name}"),
    }
}

/// Which harnesses are enabled on this host, either fixed by `--agents` or read live from
/// `agents.json` in the daemon's home.
#[derive(Clone, Debug)]
pub struct Policy {
    store: Option<Store>,
    allowed: Option<BTreeSet<String>>,
}

impl Policy {
    pub fn new(store: Store, allowed: Option<BTreeSet<String>>) -> Self {
        Self { store: Some(store), allowed }
    }

    #[cfg(test)]
    pub fn allow_all() -> Self {
        Self { store: None, allowed: None }
    }

    pub fn enabled(&self, id: &str) -> bool {
        if let Some(allowed) = &self.allowed {
            return allowed.contains(id);
        }
        self.store.as_ref().is_none_or(|s| !s.disabled_agents().contains(id))
    }

    pub fn disabled(&self) -> Vec<String> {
        if let Some(allowed) = &self.allowed {
            return KNOWN.iter().filter(|id| !allowed.contains(**id)).map(|id| (*id).to_string()).collect();
        }
        self.store.as_ref().map(|s| s.disabled_agents().into_iter().collect()).unwrap_or_default()
    }

    pub fn fingerprint(&self) -> BTreeSet<String> {
        if let Some(allowed) = &self.allowed {
            return KNOWN.iter().filter(|id| !allowed.contains(**id)).map(|id| (*id).to_string()).collect();
        }
        self.store.as_ref().map(Store::disabled_agents).unwrap_or_default()
    }
}

/// The agents the daemon serves: the first is the one a session or request without an agent is
/// of.
pub fn list() -> Vec<AgentInfo> {
    vec![claude::info()]
}

/// A request's agent (none: the first) is Claude Code.
pub fn is_claude(agent: Option<&str>) -> bool {
    agent.is_none_or(|id| id == claude::ID)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_resolves_aliases_and_rejects_invalid_names() {
        assert_eq!(canonical("cc").unwrap(), "claude");
        assert_eq!(canonical("Claude-Code").unwrap(), "claude");
        assert_eq!(canonical("AGY").unwrap(), "antigravity");
        assert_eq!(canonical("dsh").unwrap(), "dsh");
        assert_eq!(canonical("deepseek-harness").unwrap(), "dsh");
        assert_eq!(canonical("custom_1").unwrap(), "custom_1");
        assert!(canonical("").is_err());
        assert!(canonical("bad/name").is_err());
    }

    #[test]
    fn policy_enforces_allowed_override_and_disabled_store() {
        let dir = std::env::temp_dir().join(format!("aeon-agents-policy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = Store::open(Some(dir.clone())).unwrap();
        store.set_agent_enabled("dsh", false).unwrap();

        let from_store = Policy::new(store.clone(), None);
        assert!(from_store.enabled("claude"));
        assert!(from_store.enabled("antigravity"));
        assert!(!from_store.enabled("dsh"));
        assert_eq!(from_store.disabled(), vec!["codex", "dsh"]);

        let pinned = Policy::new(store, Some(BTreeSet::from(["antigravity".into()])));
        assert!(!pinned.enabled("claude"));
        assert!(pinned.enabled("antigravity"));
        assert!(!pinned.enabled("dsh"));
        assert_eq!(pinned.disabled(), vec!["claude", "codex", "dsh"]);

        std::fs::remove_dir_all(&dir).unwrap();
    }
}
