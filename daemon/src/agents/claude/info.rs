//! Claude Code as clients pick from it: its name and its permission modes, as the desktop app's
//! menu lists them.

use aeon_proto::agent::{AgentInfo, AgentMode, ModeKind};

/// What sessions and requests name Claude Code by.
pub const ID: &str = "claude";

/// Claude Code's permission modes: in the desktop app's menu's order, each with how much it does
/// without asking. From within a session the desktop app moves it only to a lower one
/// (`plan` < `default` < `acceptEdits` < `auto` < `bypassPermissions`); `dontAsk` is outside that
/// order. A phone offers the four the menu has; the others it only names.
pub fn info() -> AgentInfo {
    let mode = |id: &str, kind, title: &str, rank, offered| AgentMode {
        id: id.into(),
        kind,
        title: title.into(),
        description: None,
        rank,
        offered,
    };
    AgentInfo {
        id: ID.into(),
        name: "Claude".into(),
        product: Some("Claude Code".into()),
        short: Some("CC".into()),
        modes: vec![
            mode("default", ModeKind::Ask, "Ask", Some(1), true),
            mode("acceptEdits", ModeKind::AcceptEdits, "Accept Edits", Some(2), true),
            mode("plan", ModeKind::Plan, "Plan", Some(0), true),
            mode("auto", ModeKind::Auto, "Auto", Some(3), true),
            mode("bypassPermissions", ModeKind::Bypass, "Bypass Permissions", Some(4), false),
            mode("dontAsk", ModeKind::DontAsk, "Don't Ask", None, false),
        ],
        raises_open: false,
        workspaces: false,
        // Claude Code's own, `permissions.defaultMode` in its settings, isn't read here.
        default_mode: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::run::PERMISSION_MODES;

    #[test]
    fn a_run_takes_every_mode_a_phone_is_offered() {
        let info = info();
        for mode in info.modes.iter().filter(|m| m.offered) {
            assert!(PERMISSION_MODES.contains(&mode.id.as_str()), "{} isn't a mode a run takes", mode.id);
        }
    }
}
