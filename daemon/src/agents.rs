//! The agents whose sessions the daemon serves, each with its adapter: what turns the agent's own
//! record of a session into the timeline clients draw (`aeon_proto::timeline`). A client reads no
//! agent's format; a new agent is a new adapter here.

pub mod claude;
