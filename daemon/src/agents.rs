//! The agents whose sessions the daemon serves, each with its adapter: what turns the agent's own
//! record of a session into the timeline clients draw (`aeon_proto::timeline`), and what clients
//! pick from it (`aeon_proto::agent`). A client reads no agent's format; a new agent is a new
//! adapter here.

use aeon_proto::agent::AgentInfo;

pub mod claude;
pub mod hosted;

/// The agents the daemon serves: the first is the one a session or request without an agent is
/// of.
pub fn list() -> Vec<AgentInfo> {
    vec![claude::info()]
}

/// A request's agent (none: the first) is Claude Code.
pub fn is_claude(agent: Option<&str>) -> bool {
    agent.is_none_or(|id| id == claude::ID)
}
