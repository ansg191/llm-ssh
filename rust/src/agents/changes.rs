//! What the app learns about a conversation, and what it can do in it.
//!
//! This crosses the C interface as JSON. It is Tern's own format and not that of ACP, which
//! leaves more open and changes more often. A test writes examples of all of it to
//! `llm-sshTests/AgentChanges.json`, for the Swift side to read.

use serde::{Deserialize, Serialize};

use super::diff::Diff;

/// Something new. The app keeps the rest as it was.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum Change {
    /// The conversation starts over: all items are gone.
    Reset,
    /// An item that is new, or replaces the one with the same ID. They are shown in the order of
    /// their IDs.
    Item(Item),
    /// All that the agent waits for.
    Permissions { permissions: Vec<Permission> },
    /// All that can be chosen.
    Options { options: Vec<ConfigOption> },
    /// All commands that a message can start with.
    Commands { commands: Vec<Command> },
    /// How much the model has in view.
    Usage { used: u64, size: u64 },
    /// More of the agent's saved sessions, or the first after `listSessions`.
    Sessions {
        sessions: Vec<Session>,
        /// Whether this is the start of a list, so that the ones from before are out of date.
        is_first: bool,
        is_last: bool,
    },
    /// The agent has these prompts, by their IDs. Until it says so, one may be lost.
    Received { prompts: Vec<String> },
    /// Where the conversation stands.
    State(State),
    /// The app now knows all that happened before it attached.
    CaughtUp {
        /// How many seconds ago the agent wrote something, if the server can tell.
        quiet_seconds: Option<u64>,
    },
    /// Nothing comes after this.
    Closed(Closed),
}

/// A part of the conversation.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Item {
    pub id: usize,
    #[serde(flatten)]
    pub content: Content,
}

/// What an item shows.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Content {
    /// What the user wrote.
    User { text: String },
    /// What the agent says, in Markdown.
    Agent { text: String },
    /// What the agent thinks.
    Thought { text: String },
    /// What the agent is going to do.
    Plan { entries: Vec<PlanEntry> },
    /// Something that the agent does.
    Tool(Box<Tool>),
    /// The agent stopped before it was done.
    Stopped { reason: StopReason },
    /// The agent couldn't do what it was asked for, and says why.
    Failed { message: String },
}

/// A step of the agent's plan.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PlanEntry {
    pub text: String,
    pub status: Status,
}

/// How far something has come.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Status {
    #[default]
    Pending,
    Running,
    Done,
    Failed,
    /// The turn ended before this did.
    Stopped,
}

/// Why the agent stopped before it was done.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum StopReason {
    Cancelled,
    /// The model may not write more.
    MaxTokens,
    /// The agent may not ask the model more often.
    MaxRequests,
    Refusal,
    Other,
}

/// What a tool does, which decides how the app shows it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ToolKind {
    Read,
    Edit,
    Delete,
    Move,
    Search,
    Execute,
    Think,
    Fetch,
    SwitchMode,
    #[default]
    Other,
}

/// Something that the agent does, with a command or a file, say.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Tool {
    #[serde(rename = "tool")]
    pub kind: ToolKind,
    pub status: Status,
    /// What the agent calls it.
    pub title: String,
    /// The whole command, if it runs one.
    pub command: Option<String>,
    /// Where the command runs, if that isn't the session's folder.
    pub folder: Option<String>,
    /// The file it's about, relative to the session's folder if it's in there.
    pub path: Option<String>,
    /// What came out of it.
    pub output: String,
    /// How many lines came out of it in all. `output` may have less.
    pub line_count: usize,
    pub diffs: Vec<Diff>,
    /// Whether `output` is what the agent wants people to see, and not just what the tool returned.
    #[serde(skip)]
    pub is_output_for_people: bool,
}

/// Something that the agent only does if the user lets it.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Permission {
    pub id: String,
    pub tool: Tool,
    /// All that the agent passes to the tool, as JSON.
    pub input: Option<String>,
    /// The answers that the agent takes, in its order.
    pub options: Vec<PermissionOption>,
}

/// An answer that the user can give.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PermissionOption {
    pub id: String,
    pub name: String,
    pub kind: PermissionKind,
}

/// What an answer allows, and for how long.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum PermissionKind {
    AllowOnce,
    AllowAlways,
    RejectOnce,
    RejectAlways,
    /// One that this version of Tern doesn't know.
    Other,
}

/// Something about the session that the user can choose.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ConfigOption {
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    pub category: Category,
    /// One of the choices.
    pub value: String,
    /// `true` and `false` for something to turn on and off.
    pub choices: Vec<Choice>,
    #[serde(rename = "isToggle")]
    pub is_toggle: bool,
}

/// What an option is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Category {
    Mode,
    Model,
    Effort,
    Other,
}

/// A value that an option can have.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Choice {
    pub value: String,
    pub name: String,
    pub description: Option<String>,
    /// The name of the group it's in, if there are groups.
    pub group: Option<String>,
}

/// A command that a message can start with, after a `/`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Command {
    pub name: String,
    pub description: String,
    /// What to write after it.
    pub hint: Option<String>,
}

/// A session that the agent has saved.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Session {
    pub id: String,
    pub folder: String,
    pub title: Option<String>,
    /// When something last happened in it, as ISO 8601.
    pub updated_at: Option<String>,
}

/// Where the conversation stands, and what the agent can do.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct State {
    pub phase: Phase,
    /// What went wrong with the session, until the next attempt.
    pub problem: Option<Problem>,
    pub session_id: Option<String>,
    pub title: Option<String>,
    pub folder: Option<String>,
    /// What the agent calls itself.
    pub agent_name: Option<String>,
    pub agent_version: Option<String>,
    /// Whether it can go on with a session that it has saved.
    pub can_load: bool,
    /// Whether it can list them.
    pub can_list: bool,
    /// The ways to sign in.
    pub sign_in: Vec<SignIn>,
}

/// What the agent is doing, or waits for.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Phase {
    /// The agent hasn't said anything yet.
    #[default]
    Starting,
    /// It waits for a session to be made or loaded.
    Idle,
    /// It makes or loads one.
    Opening,
    /// It waits for a message.
    Ready,
    Working,
    /// It waits for a permission.
    NeedsYou,
}

/// Why there is no session, or why it can't go on.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Problem {
    pub kind: ProblemKind,
    /// What the agent says about it.
    pub message: String,
}

/// What the user can do about a problem.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ProblemKind {
    /// The user has to sign in first.
    SignIn,
    /// The session is open somewhere else.
    Busy,
    /// It speaks another version of ACP.
    Unsupported,
    Failed,
}

/// A way to sign in, in a terminal.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SignIn {
    pub name: String,
    pub description: Option<String>,
    /// What to add to the agent's command line for it. Empty if the agent doesn't say.
    pub arguments: Vec<String>,
}

/// Why there is nothing more to read.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "reason", rename_all = "camelCase")]
pub enum Closed {
    /// The agent has ended. The last line that it wrote to stderr may say why.
    Exited {
        status: Option<i32>,
        complaint: String,
    },
    /// There is no such agent on the server any more.
    Gone,
    /// Somebody else attached to the agent, with the same app on another device, say. Only one can
    /// talk to it at a time.
    ///
    /// Before this was known, the agent may already have answered messages that only the other one
    /// knows. So don't go on from this attachment. Another one has to read all from the start.
    Taken,
    /// The channel was closed, or the whole connection. The agent may still be there.
    Detached,
}

/// Something that the user does.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum Action {
    /// Starts a new session. Before the agent is ready, this waits for it.
    NewSession {
        folder: String,
    },
    /// Goes on with a session that the agent has saved.
    LoadSession {
        id: String,
        folder: String,
    },
    ListSessions,
    /// Asks the agent for something. The ID is the app's own, of letters, digits and hyphens. A
    /// prompt that the agent has already isn't sent again.
    Prompt {
        id: String,
        text: String,
    },
    /// Stops what the agent is doing. It also turns down all that the agent waits for.
    Cancel,
    Answer {
        permission: String,
        option: String,
    },
    SetOption {
        id: String,
        value: String,
    },
}
