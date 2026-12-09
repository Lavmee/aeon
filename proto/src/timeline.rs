//! The timeline: a session's conversation as a client draws it, whatever agent had it.
//!
//! An agent's adapter turns each line or event of its own record of a session into a [`Record`],
//! and a client draws records without reading any agent's format. A record says what was said
//! ([`Item`]), what tools were called and what they gave back ([`Tool`], [`CallResult`]), the lines
//! of the chat nobody said ([`Notice`]), and what the client keeps track of beside the chat
//! ([`Meta`]). Every field a newer daemon adds is optional, and a kind a client doesn't know is
//! `Unknown` (`Other` for a tool), so that an older client still draws the rest.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// One line of the agent's record of the session, as the timeline has it. Every line has a
/// record, an empty one for a line with nothing to draw: the numbers count the agent's lines, for
/// pages of history, a client's cache and pictures (`ImageSource::Line`).
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
pub struct Record {
    pub line: u64,
    /// When the line was written, RFC 3339; none for a line with nothing to draw.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub items: Vec<Item>,
    #[serde(default, skip_serializing_if = "Meta::is_empty")]
    pub meta: Meta,
}

/// What a record tells beside the chat.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
pub struct Meta {
    /// The folder the agent works in: a client shows paths inside it relative to it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    /// The git branch checked out there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// How much of the context window the agent's answer was given, in tokens.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_tokens: Option<u64>,
    /// The context was compacted here: it is empty until the next answer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compacted: Option<Compaction>,
}

impl Meta {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

/// A compaction of the context.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
pub struct Compaction {
    /// How many tokens the context had before it, when the agent tells.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pre_tokens: Option<u64>,
}

/// One thing a record adds to the chat, in the order the line has them.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Item {
    /// What the person said, and the pictures they sent with it.
    User {
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        pictures: Vec<Picture>,
    },
    /// What the agent said.
    Text { text: String },
    /// What the agent thought before it went on; empty when it kept the words to itself.
    Thinking { text: String },
    /// The agent called a tool.
    Call { id: String, tool: Tool },
    /// What a call gave back.
    Result(CallResult),
    /// A line of the chat that nobody said.
    Notice { notice: Notice },
    /// Work a call left in the background ended.
    TaskEnded {
        /// The call that started it.
        call: String,
        status: TaskStatus,
        /// A command's exit code, when told.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        exit_code: Option<i64>,
    },
    /// An error cut the turn short: its kind (`rate_limit`, `authentication_failed`, …) and the
    /// agent's words for it, which a client shows as the agent's.
    TurnError { kind: String, text: String },
    /// The turn ended as it should, this long after it started, in ms by the agent's own clock,
    /// so that history tells it as it was told live. Claude Code's records give none: the end of
    /// a turn a client ran comes with the run (`RunEvent::TurnEnded`).
    TurnEnded { duration_ms: u64 },
    /// A kind of item from a newer daemon.
    #[serde(other)]
    Unknown,
}

/// A picture in a record, by its number among the record's pictures: a client asks for its bytes
/// by that number (`ImageSource::Line`). The numbers go in the order of the line's content, a
/// result's own pictures where the result is, and after them the picture files the line's call
/// gave the person.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Picture {
    pub index: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    /// The file it is on the computer, for a picture the agent gave the person: a client names
    /// it by it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

/// What a call gave back.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
pub struct CallResult {
    /// The call's id.
    pub call: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub error: bool,
    /// Its text.
    #[serde(default)]
    pub output: String,
    /// What an edit did to the file, numbered as the file was before and after it; `[]` for a file
    /// the edit made. None when the result doesn't say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hunks: Option<Vec<Hunk>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pictures: Vec<Picture>,
    /// The files the call gave the person that aren't pictures, by path: a client names them.
    /// The pictures it gave are among `pictures`, each with its `path`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<String>,
    /// The person's answers to the agent's questions, by the question's words.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answers: Option<Vec<Answer>>,
    /// The call's work goes on in the background: its end comes later, as `Item::TaskEnded`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub background: bool,
}

/// A part of a file an edit changed, as a unified diff has it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Hunk {
    /// Where it starts in the file before the edit and after it, and how many lines it spans in each.
    pub old_start: u64,
    pub old_count: u64,
    pub new_start: u64,
    pub new_count: u64,
    /// Its lines, each with its mark: `-` removed, `+` added, a space kept. A `\` line tells of the
    /// line before it (`\ No newline at end of file`).
    pub lines: Vec<String>,
}

/// An answer to one of the agent's questions.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Answer {
    pub question: String,
    /// None when the person left it without one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answer: Option<String>,
}

/// A line of the chat that nobody said.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Notice {
    /// Someone stopped the turn.
    Interrupted,
    /// The context was compacted.
    Compacted,
    /// What a command of the agent's own printed (`/model`).
    CommandOutput { text: String },
    /// Work left in the background ended: its name, when told, and how.
    Task {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
        status: TaskStatus,
    },
    /// Another agent reported back (its name), or another session sent a message.
    Report {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        from: Option<String>,
    },
    #[serde(other)]
    Unknown,
}

/// How work in the background ended.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TaskStatus {
    /// It ended by itself; a command's exit code says whether it went well.
    Finished,
    Failed,
    /// Someone stopped it.
    Stopped,
}

/// A tool call, as a client tells of it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Tool {
    /// The agent's name for the tool, as a person reads it: `Bash`, `github · create_issue`.
    pub name: String,
    /// What one line about the call names it by, when anything does.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subject: Option<Subject>,
    #[serde(flatten)]
    pub kind: ToolKind,
    /// The arguments the call was given, as the agent names them, for its details. Empty when
    /// the kind's own fields hold the call (a command, an edit, a question).
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub args: Map<String, Value>,
}

/// What a call is about, in one line.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Subject {
    /// A file or folder: a client shows it relative to the session's folder.
    Path(String),
    Text(String),
}

/// What kind of work a call does, with what a client needs of it.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ToolKind {
    /// Runs a shell command.
    Command {
        command: String,
        /// What it does in words, as the agent described it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        /// Left running in the background: its end comes as `Item::TaskEnded`.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        background: bool,
    },
    /// Looks at the output of work left in the background, or stops it.
    TaskControl { action: TaskAction, target: TaskTarget },
    /// Reads a file.
    Read,
    /// Changes a file: what it replaced and with what, when the call says.
    Edit {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        edits: Option<Vec<TextEdit>>,
    },
    /// Writes a whole file.
    Write { content: String },
    /// Searches the code.
    Search,
    /// Opens a web page.
    Fetch,
    /// Searches the web.
    WebSearch,
    /// Sets an agent going.
    Agent {
        /// Its type.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent: Option<String>,
        /// What it was sent to do.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        /// The call answers at once and the agent works in the background.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        background: bool,
    },
    /// Writes the agent's to-do list, all of it.
    Todo { items: Vec<PlanItem> },
    /// Asks the person questions.
    Question { questions: Vec<Question> },
    /// Proposes a plan for the person to approve.
    Plan { plan: String },
    /// Updates the task list the person follows: a whole new list, the next item started, or items
    /// marked done and one started, by their numbers from 1.
    Progress {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        items: Option<Vec<PlanItem>>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        advance: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        done: Vec<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        start: Option<u32>,
    },
    /// Ends the turn with a recap and, maybe, a question with answers to pick: the task list is
    /// done.
    NextStep {
        #[serde(default)]
        recap: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ask: Option<String>,
        /// What a button sends as the answer, the agent's pick first.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        replies: Vec<String>,
    },
    /// Gives the person files to look at: what the agent says of them, and their paths as it
    /// named them. What it gave comes with the result (`CallResult::pictures`, `files`).
    Files {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        caption: Option<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        paths: Vec<String>,
    },
    /// Opens an artifact.
    Artifact,
    /// Opens a skill.
    Skill,
    /// Messages another agent.
    Message,
    /// The agent's own business rather than a step of its work (loading tools): not shown.
    Internal,
    /// Any other tool, and a kind from a newer daemon.
    #[serde(other)]
    Other,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TaskAction {
    Output,
    Stop,
}

/// Whose work a `TaskControl` call is about.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TaskTarget {
    /// A shell command.
    Command,
    /// Any task: a command, an agent.
    Task,
}

/// One replacement in a file.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct TextEdit {
    pub old: String,
    pub new: String,
}

/// An item of a to-do or task list.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct PlanItem {
    pub text: String,
    /// How it reads while under way (`Checking the build`), when it reads otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_text: Option<String>,
    pub status: PlanStatus,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PlanStatus {
    Pending,
    InProgress,
    Done,
}

/// One of the agent's questions.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Question {
    pub question: String,
    /// A short title over it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub header: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<QuestionOption>,
    /// Several options may be picked.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub multi_select: bool,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct QuestionOption {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_tool_reads_as_one_object() {
        let tool = Tool {
            name: "Bash".into(),
            subject: Some(Subject::Text("swift build".into())),
            kind: ToolKind::Command { command: "swift build".into(), description: None, background: true },
            args: Map::new(),
        };
        let value = serde_json::to_value(&tool).unwrap();
        assert_eq!(
            value,
            json!({"name": "Bash", "subject": {"text": "swift build"}, "kind": "command", "command": "swift build", "background": true})
        );
        assert_eq!(serde_json::from_value::<Tool>(value).unwrap(), tool);
    }

    #[test]
    fn what_a_newer_daemon_adds_reads_as_unknown() {
        let tool: Tool = serde_json::from_value(json!({"name": "x", "kind": "teleport", "where": "moon"})).unwrap();
        assert_eq!(tool.kind, ToolKind::Other);
        let record: Record = serde_json::from_value(json!({
            "line": 3,
            "items": [{"type": "hologram"}, {"type": "notice", "notice": {"kind": "eclipse"}}, {"type": "text", "text": "hi"}],
            "meta": {"mood": "good"},
        }))
        .unwrap();
        assert_eq!(
            record.items,
            vec![Item::Unknown, Item::Notice { notice: Notice::Unknown }, Item::Text { text: "hi".into() }]
        );
    }

    #[test]
    fn files_given_read_by_the_names_the_apps_decode() {
        // A change here is a change in AeonCore too.
        let tool = Tool {
            name: "SendUserFile".into(),
            subject: None,
            kind: ToolKind::Files { caption: Some("Two screens".into()), paths: vec!["/a/1.png".into()] },
            args: Map::new(),
        };
        assert_eq!(
            serde_json::to_value(&tool).unwrap(),
            json!({"name": "SendUserFile", "kind": "files", "caption": "Two screens", "paths": ["/a/1.png"]})
        );
        let result = CallResult {
            call: "c".into(),
            pictures: vec![Picture { index: 0, width: Some(780), height: Some(1688), path: Some("/a/1.png".into()) }],
            files: vec!["/a/notes.md".into()],
            ..CallResult::default()
        };
        assert_eq!(
            serde_json::to_value(Item::Result(result)).unwrap(),
            json!({"type": "result", "call": "c", "output": "",
                "pictures": [{"index": 0, "width": 780, "height": 1688, "path": "/a/1.png"}], "files": ["/a/notes.md"]})
        );
    }

    #[test]
    fn a_turns_end_says_how_long_it_took() {
        // The apps decode it by these names: a change here is a change in AeonCore too.
        let ended = Item::TurnEnded { duration_ms: 372_000 };
        assert_eq!(serde_json::to_value(&ended).unwrap(), json!({"type": "turn_ended", "duration_ms": 372_000}));
    }

    #[test]
    fn an_empty_record_is_its_line() {
        let record = Record { line: 7, ..Record::default() };
        assert_eq!(serde_json::to_string(&record).unwrap(), r#"{"line":7}"#);
    }
}
