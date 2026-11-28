//! The slash commands a session can run, for a phone's composer. Claude Code lists them itself:
//! the aeon mod in each session open on the Mac sends its `$.command.list()` when the session
//! starts and whenever it changes, and the runs this daemon starts answer `initialize` with theirs
//! and say `commands_changed`. A folder has commands of its own (its `.claude`, the plugins it
//! enables), so the latest list of each folder is kept, in the daemon's home, for a phone to have
//! one before anything ran there again; a folder not seen yet gets the latest list of another.
//!
//! A phone sends a command as a message, `/name args`, which both a session on the Mac and a run
//! take as typed. Claude Code's own commands that only draw a picker or a panel on the Mac, or
//! that the phone has its own control for, are left out.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Mutex;

use aeon_proto::SlashCommand;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::store::now_ms;

/// Folders kept; the one seen longest ago goes first.
const KEEP_FOLDERS: usize = 64;
/// The menu shows two lines of a description: a first sentence up to this long stays whole.
const SENTENCE_CHARS: usize = 160;
/// Otherwise the description is cut at a word before this many characters.
const CUT_CHARS: usize = 140;

/// Claude Code's own commands a phone has no use for: they draw a picker or a panel on the Mac,
/// set what the phone sets itself (the model, the mode, the context it shows), or leave, reset or
/// rename the session.
const MAC_ONLY: &[&str] = &[
    "add-dir",
    "agents",
    "auto-mode-setup",
    "autocompact",
    "bashes",
    "branch",
    "btw",
    "bug",
    "checkpoint",
    "chrome",
    "clear",
    "color",
    "config",
    "context",
    "copy",
    "cost",
    "design-consent",
    "design-revoke",
    "desktop",
    "effort",
    "exit",
    "export",
    "extra-usage",
    "fast",
    "feedback",
    "focus",
    "heapdump",
    "help",
    "hooks",
    "ide",
    "import",
    "install-github-app",
    "install-slack-app",
    "keybindings",
    "list-agents",
    "login",
    "logout",
    "mcp",
    "memory",
    "migrate-installer",
    "mobile",
    "model",
    "output-style",
    "passes",
    "permissions",
    "plan",
    "plugin",
    "plugins",
    "privacy-settings",
    "quit",
    "release-notes",
    "reload-plugins",
    "reload-skills",
    "remote-control",
    "remote-env",
    "rename",
    "resume",
    "rewind",
    "sandbox",
    "session",
    "skill-doctor",
    "skills",
    "stats",
    "status",
    "statusline",
    "stickers",
    "tasks",
    "team-onboarding",
    "teleport",
    "terminal-setup",
    "theme",
    "think-back",
    "thinkback",
    "todos",
    "upgrade",
    "usage",
    "usage-credits",
    "vim",
    "voice",
    "workflow-launch-exec",
];

/// A command as Claude Code lists it.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Command {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argument_hint: Option<String>,
    /// Claude Code's own, rather than a skill's, a plugin's, the person's or an MCP server's.
    #[serde(default)]
    pub builtin: bool,
}

#[derive(Serialize, Deserialize, Default)]
struct Kept {
    folders: HashMap<String, Folder>,
}

#[derive(Serialize, Deserialize, Clone)]
struct Folder {
    seen_ms: u64,
    commands: Vec<Command>,
}

pub struct Commands {
    /// Where the lists are kept between runs of the daemon; `None` keeps them in memory only.
    path: Option<PathBuf>,
    kept: Mutex<Kept>,
}

impl Commands {
    /// The lists kept at `path`, if any.
    pub fn load(path: Option<PathBuf>) -> Self {
        let kept = path
            .as_ref()
            .and_then(|p| std::fs::read(p).ok())
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        Self { path, kept: Mutex::new(kept) }
    }

    /// What a session in `cwd` can run now. An empty list is a list that failed, not a folder
    /// without commands: Claude Code always has its own.
    pub fn observe(&self, cwd: &str, commands: Vec<Command>) {
        if commands.is_empty() {
            return;
        }
        let cwd = normalize(cwd);
        let mut kept = self.kept.lock().unwrap();
        let changed = kept.folders.get(&cwd).is_none_or(|f| f.commands != commands);
        kept.folders.insert(cwd, Folder { seen_ms: now_ms(), commands });
        while kept.folders.len() > KEEP_FOLDERS {
            let Some(oldest) = kept.folders.iter().min_by_key(|(_, f)| f.seen_ms).map(|(k, _)| k.clone()) else {
                break;
            };
            kept.folders.remove(&oldest);
        }
        if changed && let Some(path) = &self.path {
            // A few dozen kilobytes, and only when a list changed.
            let saved = serde_json::to_vec(&*kept).map_err(anyhow::Error::from).and_then(|bytes| {
                let tmp = path.with_extension("json.tmp");
                std::fs::write(&tmp, bytes)?;
                std::fs::rename(&tmp, path)?;
                Ok(())
            });
            if let Err(e) = saved {
                tracing::warn!("keeping the slash commands: {e:#}");
            }
        }
    }

    /// A message of a run this daemon started: the answer to its `initialize`, or a
    /// `commands_changed`, each with the run's whole list.
    /// `{"type":"control_response","response":{"response":{"commands":[{"name":…,"description":…,"argumentHint":…}]}}}`
    pub fn observe_run(&self, cwd: &str, msg: &Value) {
        let list = match msg.get("type").and_then(Value::as_str) {
            Some("control_response") => msg.pointer("/response/response/commands"),
            Some("system") if msg.get("subtype").and_then(Value::as_str) == Some("commands_changed") => {
                msg.get("commands")
            }
            _ => None,
        };
        let Some(list) = list.and_then(Value::as_array) else { return };
        let commands = list
            .iter()
            .filter_map(|c| {
                Some(Command {
                    name: c.get("name")?.as_str()?.to_string(),
                    description: c.get("description").and_then(Value::as_str).unwrap_or_default().to_string(),
                    argument_hint: c
                        .get("argumentHint")
                        .and_then(Value::as_str)
                        .filter(|h| !h.trim().is_empty())
                        .map(str::to_string),
                    builtin: c.get("builtin").and_then(Value::as_bool).unwrap_or(false),
                })
            })
            .collect();
        self.observe(cwd, commands);
    }

    /// What a phone may run in a session in `cwd`, in Claude Code's order: that folder's list, or
    /// the latest of any while it has none.
    pub fn for_phone(&self, cwd: &str) -> Vec<SlashCommand> {
        let kept = self.kept.lock().unwrap();
        let Some(folder) =
            kept.folders.get(&normalize(cwd)).or_else(|| kept.folders.values().max_by_key(|f| f.seen_ms))
        else {
            return Vec::new();
        };
        // `/name` runs Claude Code's own command of that name when there is one, else the first.
        let builtins: HashSet<&str> = folder.commands.iter().filter(|c| c.builtin).map(|c| c.name.as_str()).collect();
        let mut names = HashSet::new();
        folder
            .commands
            .iter()
            .filter(|c| c.builtin || !builtins.contains(c.name.as_str()))
            .filter(|c| names.insert(c.name.as_str()))
            .filter(|c| {
                !c.name.is_empty() && !c.name.starts_with('_') && !(c.builtin && MAC_ONLY.contains(&c.name.as_str()))
            })
            .map(|c| SlashCommand {
                name: c.name.clone(),
                description: short(&c.description),
                argument_hint: c.argument_hint.clone(),
            })
            .collect()
    }
}

/// The same folder with or without a slash at its end.
fn normalize(cwd: &str) -> String {
    let trimmed = cwd.trim_end_matches('/');
    if trimmed.is_empty() { cwd.to_string() } else { trimmed.to_string() }
}

/// A description on one line, for two in the menu: its first sentence when that is short enough,
/// else cut at a word. Skills' descriptions go on for paragraphs of when to use them.
fn short(description: &str) -> String {
    let text = description.split_whitespace().collect::<Vec<_>>().join(" ");
    if text.chars().count() <= CUT_CHARS {
        return text;
    }
    if let Some(end) = text.find(". ").map(|i| i + 1)
        && text[..end].chars().count() <= SENTENCE_CHARS
    {
        return text[..end].to_string();
    }
    let cut: String = text.chars().take(CUT_CHARS).collect();
    let cut = cut.rsplit_once(' ').map_or(cut.as_str(), |(head, _)| head);
    format!("{}…", cut.trim_end_matches([',', ';', ':', '—', '-', ' ']))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn command(name: &str, builtin: bool) -> Command {
        Command { name: name.into(), description: format!("{name} it"), argument_hint: None, builtin }
    }

    fn names(list: &[SlashCommand]) -> Vec<&str> {
        list.iter().map(|c| c.name.as_str()).collect()
    }

    #[test]
    fn keeps_each_folders_list_and_leaves_out_what_only_the_mac_can_do() {
        let path = std::env::temp_dir().join(format!("ccr-commands-{}.json", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let commands = Commands::load(Some(path.clone()));
        assert!(commands.for_phone("/a").is_empty());

        commands.observe(
            "/a/",
            vec![
                command("compact", true),
                command("model", true),
                command("__remote-workflow", true),
                command("code-review", true),
                // `/model` runs the picker, not a skill of that name.
                command("model", false),
                command("deploy", false),
                command("deploy", false),
            ],
        );
        assert_eq!(names(&commands.for_phone("/a")), ["compact", "code-review", "deploy"]);
        // A folder not seen yet gets the latest list of another.
        assert_eq!(names(&commands.for_phone("/b")), ["compact", "code-review", "deploy"]);

        commands.observe("/b", vec![command("init", true)]);
        commands.observe("/b", Vec::new());
        assert_eq!(names(&commands.for_phone("/b")), ["init"]);
        assert_eq!(names(&commands.for_phone("/a")), ["compact", "code-review", "deploy"]);

        // Kept for the next run of the daemon.
        let again = Commands::load(Some(path.clone()));
        assert_eq!(names(&again.for_phone("/a")), ["compact", "code-review", "deploy"]);
        std::fs::remove_file(&path).unwrap();
    }

    #[test]
    fn reads_a_runs_list() {
        let commands = Commands::load(None);
        commands.observe_run(
            "/a",
            &json!({"type": "control_response", "response": {"subtype": "success", "request_id": "ccr_1",
            "response": {"commands": [
                {"name": "review", "description": "Review a pull request", "argumentHint": "<pr>", "builtin": true},
                {"name": "config", "description": "Open config", "argumentHint": "", "builtin": true},
                {"name": "engineering:debug", "description": "Debug it", "argumentHint": ""},
            ]}}}),
        );
        let list = commands.for_phone("/a");
        assert_eq!(names(&list), ["review", "engineering:debug"]);
        assert_eq!(list[0].argument_hint.as_deref(), Some("<pr>"));
        assert_eq!(list[1].argument_hint, None);

        commands.observe_run(
            "/a",
            &json!({"type": "system", "subtype": "commands_changed", "session_id": "s", "uuid": "u",
            "commands": [{"name": "init", "description": "Make CLAUDE.md", "argumentHint": "", "builtin": true}]}),
        );
        assert_eq!(names(&commands.for_phone("/a")), ["init"]);
        // Other messages carry no list.
        commands.observe_run("/a", &json!({"type": "assistant", "message": {}}));
        assert_eq!(names(&commands.for_phone("/a")), ["init"]);
    }

    #[test]
    fn shortens_long_descriptions() {
        assert_eq!(short("  Review  code\nchanges. "), "Review code changes.");
        let skill = "Review code changes for security, performance, and correctness. Trigger with a PR URL or diff, \
                     \"review this before I merge\", \"is this code safe?\", or when checking a change for N+1 queries.";
        assert_eq!(short(skill), "Review code changes for security, performance, and correctness.");
        let long = "Use this skill whenever you are about to create ANY chart, graph, plot, dashboard, or data visualization, \
                    in ANY output medium — an HTML or React artifact, inline SVG, plotting code in any library. Read it first.";
        let cut = short(long);
        assert!(cut.ends_with('…') && cut.chars().count() <= CUT_CHARS + 1, "{cut}");
        assert!(cut.starts_with("Use this skill whenever"));
    }
}
