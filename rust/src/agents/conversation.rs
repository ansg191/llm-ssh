//! What an agent and Tern tell each other over ACP, and what that means for the app.
//!
//! All of it can be found out again from what the server keeps: what the agent wrote, and what was
//! sent to it. So a message of Tern's own counts in the same way whether it's being sent or read
//! back, and nothing depends on what the phone remembers. This is why the ACP types are used here
//! without the SDK that goes with them, which keeps open requests in memory.
//!
//! Agents may be newer than Tern. What it doesn't understand, it leaves out, a piece at a time.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::mem;

use agent_client_protocol_schema::ProtocolVersion;
use agent_client_protocol_schema::v1::{
    AuthCapabilities, AuthMethod, AvailableCommandInput, ClientCapabilities, ContentBlock,
    ContentChunk, Implementation, InitializeRequest, InitializeResponse, ListSessionsResponse,
    LoadSessionResponse, NewSessionResponse, PermissionOption as AcpPermissionOption,
    PermissionOptionKind, PlanEntryStatus, SessionConfigKind, SessionConfigOption,
    SessionConfigOptionCategory, SessionConfigSelectOption, SessionConfigSelectOptions,
    SessionModeState, SessionNotification, SessionUpdate, SetSessionConfigOptionResponse,
    ToolCallUpdate,
};
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};

use super::changes::{
    Action, Category, Change, Choice, Command, ConfigOption, Content, Item, Permission,
    PermissionKind, PermissionOption, Phase, PlanEntry, Problem, ProblemKind, Session, SignIn,
    State, Status, StopReason, Tool,
};
use super::command::is_valid_id;
use super::log::{End, Log, Piece};
use super::rpc::{self, Failure, Message};
use super::tool;

const INITIALIZE: &str = "initialize";
const NEW_SESSION: &str = "session/new";
const LOAD_SESSION: &str = "session/load";
const LIST_SESSIONS: &str = "session/list";
const PROMPT: &str = "session/prompt";
const CANCEL: &str = "session/cancel";
const SET_MODE: &str = "session/set_mode";
const SET_OPTION: &str = "session/set_config_option";
const UPDATE: &str = "session/update";
const REQUEST_PERMISSION: &str = "session/request_permission";

/// The ID of the option that stands for the session's mode, if the agent only has the older way to
/// set one.
const MODE_OPTION: &str = "tern-session-mode";
/// How many pages of saved sessions Tern asks for. An agent may never stop having more.
const PAGE_LIMIT: usize = 20;

/// What Tern waits for an answer to.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Request {
    Initialize,
    New,
    Load,
    /// `page` is `None` if it was an earlier Tern that asked, whose user is no longer waiting.
    List {
        page: Option<usize>,
    },
    Prompt,
    SetMode(String),
    SetOption,
}

/// A message to the agent that may not have arrived.
#[derive(Debug)]
struct Unconfirmed {
    key: String,
    message: String,
}

/// A permission that the agent waits for.
#[derive(Debug, PartialEq)]
struct Waiting {
    permission: Permission,
    /// The ID of the agent's request.
    request_id: Value,
}

/// A request that Tern can't do anything with, but has to answer.
#[derive(Debug)]
struct Unknown {
    key: String,
    id: Value,
    method: String,
}

/// The conversation with one agent, over any number of connections.
#[derive(Debug)]
pub struct Conversation {
    /// Starts the IDs of this Tern's requests, so that no other's are the same.
    prefix: String,
    request_count: usize,
    log: Log,
    is_caught_up: bool,
    /// The keys of all messages to the agent that counted already.
    keys: HashSet<String>,
    unconfirmed: Vec<Unconfirmed>,
    /// The key of the last prompt, until something shows that the agent has it.
    sending: Option<String>,
    /// Lines for the server.
    outgoing: String,
    requests: HashMap<String, Request>,
    unknown: Vec<Unknown>,
    /// How many requests the agent has made with each ID. It may use one again after an answer.
    asked: HashMap<String, usize>,
    /// The session to open once the agent is ready.
    opening: Option<Action>,
    /// Whether to list the sessions once the agent is ready.
    wants_list: bool,
    is_initialized: bool,

    state: State,
    items: Vec<Item>,
    /// The message ID of the last item, if it is text.
    message_id: Option<String>,
    /// The item with the plan of this turn.
    plan: Option<usize>,
    /// The items of the tools, by the agent's IDs.
    tools: HashMap<String, usize>,
    permissions: Vec<Waiting>,
    options: Vec<ConfigOption>,

    // What the app doesn't know yet.
    is_reset: bool,
    changed_items: BTreeSet<usize>,
    permissions_changed: bool,
    options_changed: bool,
    /// The keys of prompts that the agent has.
    received: Vec<String>,
    /// What only replaces what was there before.
    changes: Vec<Change>,
    known_state: Option<State>,
    caught_up: Option<Change>,
}

/// Reads what an agent sent, unless it's something else than expected.
fn parse<T>(value: Value) -> Option<T>
where
    T: DeserializeOwned,
{
    serde_json::from_value(value).ok()
}

impl Conversation {
    /// Starts to read a conversation. `prefix` has to be random.
    #[must_use]
    pub fn new(prefix: String) -> Self {
        Self {
            prefix,
            request_count: 0,
            log: Log::default(),
            is_caught_up: false,
            keys: HashSet::new(),
            unconfirmed: Vec::new(),
            sending: None,
            outgoing: String::new(),
            requests: HashMap::new(),
            unknown: Vec::new(),
            asked: HashMap::new(),
            opening: None,
            wants_list: false,
            is_initialized: false,
            state: State::default(),
            items: Vec::new(),
            message_id: None,
            plan: None,
            tools: HashMap::new(),
            permissions: Vec::new(),
            options: Vec::new(),
            is_reset: false,
            changed_items: BTreeSet::new(),
            permissions_changed: false,
            options_changed: false,
            received: Vec::new(),
            changes: Vec::new(),
            known_state: None,
            caught_up: None,
        }
    }

    // MARK: The server

    /// Gets ready for a new connection, and returns the offset to attach at.
    #[must_use]
    pub fn attach(&mut self) -> u64 {
        self.is_caught_up = false;
        self.outgoing.clear();
        self.log.attach()
    }

    /// Takes what came over the connection.
    pub fn receive(&mut self, bytes: &[u8]) {
        for piece in self.log.receive(bytes) {
            match piece {
                Piece::Sent { key, message } => {
                    self.unconfirmed.retain(|sent| sent.key != key);
                    self.count(&key, &message);
                    if self.requests.get(&key) == Some(&Request::Prompt) {
                        self.sending.take_if(|sending| *sending == key);
                        self.received.push(key);
                    }
                }
                Piece::Line(line) => {
                    if let Some(message) = Message::parse(&line) {
                        self.handle(message);
                    }
                }
                Piece::CaughtUp { quiet_for } => {
                    self.is_caught_up = true;
                    for Unconfirmed { key, message } in &self.unconfirmed {
                        self.outgoing += &format!("{key} {message}\n");
                    }
                    self.caught_up = Some(Change::CaughtUp {
                        quiet_seconds: quiet_for,
                    });
                }
            }
        }
        if self.is_caught_up {
            self.go_on();
        }
    }

    /// Why the server closed the connection to the agent, if it said so.
    #[must_use]
    pub fn end(&self) -> Option<End> {
        self.log.end()
    }

    /// Takes the lines to send to the server.
    #[must_use]
    pub fn take_outgoing(&mut self) -> String {
        mem::take(&mut self.outgoing)
    }

    /// Does what was waiting for the agent, or for the past to be read.
    fn go_on(&mut self) {
        for unknown in mem::take(&mut self.unknown) {
            if !self.keys.contains(&unknown.key) {
                let message = rpc::unknown_method(&unknown.id, &unknown.method);
                self.send(unknown.key, message);
            }
        }
        if !self.is_initialized {
            let mut requests = self.requests.values();
            let is_asked = requests.any(|request| *request == Request::Initialize);
            if !is_asked && self.state.problem.is_none() {
                self.initialize();
            }
            return;
        }
        if let Some(action) = self.opening.take() {
            self.open(&action);
        }
        if mem::take(&mut self.wants_list) {
            self.list(0, None);
        }
    }

    fn send(&mut self, key: String, message: String) {
        self.count(&key, &message);
        if self.is_caught_up {
            self.outgoing += &format!("{key} {message}\n");
        }
        self.unconfirmed.push(Unconfirmed { key, message });
    }

    fn request(&mut self, method: &str, params: Value) {
        self.request_count += 1;
        let id = format!("{}-{}", self.prefix, self.request_count);
        self.request_as(id, method, params);
    }

    fn request_as(&mut self, id: String, method: &str, params: Value) {
        let message = rpc::request(&id, method, params);
        self.send(id, message);
    }

    /// Called for what an agent only says once it has the prompt.
    fn has_prompt(&mut self) {
        self.received.extend(self.sending.take());
    }

    // MARK: The user

    /// Does what the user wants. False if that isn't possible right now.
    #[must_use]
    pub fn act(&mut self, action: Action) -> bool {
        match action {
            Action::NewSession { .. } | Action::LoadSession { .. } => {
                if !matches!(self.phase(), Phase::Starting | Phase::Idle) {
                    return false;
                }
                self.opening = Some(action);
            }
            Action::ListSessions => self.wants_list = true,
            Action::Prompt { id, text } => {
                let is_new = is_valid_id(&id) && !self.keys.contains(&id);
                if !is_new || self.phase() != Phase::Ready {
                    return false;
                }
                let prompt = json!([{"type": "text", "text": text}]);
                let params = json!({"sessionId": self.state.session_id, "prompt": prompt});
                self.sending = Some(id.clone());
                self.request_as(id, PROMPT, params);
            }
            Action::Cancel => {
                if !self.is_working() {
                    return false;
                }
                let waiting = self.permissions.iter();
                let waiting: Vec<_> = waiting
                    .map(|waiting| (waiting.permission.id.clone(), waiting.request_id.clone()))
                    .collect();
                for (key, request_id) in waiting {
                    self.answer(key, &request_id, &json!({"outcome": "cancelled"}));
                }
                self.request_count += 1;
                let key = format!("{}-{}", self.prefix, self.request_count);
                let params = json!({"sessionId": self.state.session_id});
                self.send(key, rpc::notification(CANCEL, params));
            }
            Action::Answer { permission, option } => {
                let mut waiting = self.permissions.iter();
                let Some(waiting) = waiting.find(|waiting| waiting.permission.id == permission)
                else {
                    return false;
                };
                let mut options = waiting.permission.options.iter();
                if !options.any(|known| known.id == option) {
                    return false;
                }
                let request_id = waiting.request_id.clone();
                let outcome = json!({"outcome": "selected", "optionId": option});
                self.answer(permission, &request_id, &outcome);
            }
            Action::SetOption { id, value } => return self.set_option(&id, &value),
        }
        if self.is_caught_up {
            self.go_on();
        }
        true
    }

    /// Answers a permission request of the agent.
    fn answer(&mut self, key: String, request_id: &Value, outcome: &Value) {
        self.send(key, rpc::response(request_id, json!({"outcome": outcome})));
    }

    fn set_option(&mut self, id: &str, value: &str) -> bool {
        let Some(option) = self.options.iter().find(|option| option.id == id) else {
            return false;
        };
        let session = &self.state.session_id;
        if id == MODE_OPTION {
            let params = json!({"sessionId": session, "modeId": value});
            self.request(SET_MODE, params);
        } else if option.is_toggle {
            let is_on = value == "true";
            let params =
                json!({"sessionId": session, "configId": id, "type": "boolean", "value": is_on});
            self.request(SET_OPTION, params);
        } else {
            let params = json!({"sessionId": session, "configId": id, "value": value});
            self.request(SET_OPTION, params);
        }
        true
    }

    fn initialize(&mut self) {
        let auth = AuthCapabilities::new().terminal(true);
        let request = InitializeRequest::new(ProtocolVersion::V1)
            .client_capabilities(ClientCapabilities::new().auth(auth))
            .client_info(Implementation::new("Tern", env!("CARGO_PKG_VERSION")));
        self.request(INITIALIZE, json!(request));
    }

    fn open(&mut self, action: &Action) {
        match action {
            Action::NewSession { folder } => {
                self.request(NEW_SESSION, json!({"cwd": folder, "mcpServers": []}));
            }
            Action::LoadSession { id, folder } => {
                let params = json!({"sessionId": id, "cwd": folder, "mcpServers": []});
                self.request(LOAD_SESSION, params);
            }
            _ => {}
        }
    }

    fn list(&mut self, page: usize, cursor: Option<String>) {
        let params = match cursor {
            Some(cursor) => json!({"cursor": cursor}),
            None => json!({}),
        };
        self.request(LIST_SESSIONS, params);
        let id = format!("{}-{}", self.prefix, self.request_count);
        self.requests.insert(id, Request::List { page: Some(page) });
    }

    // MARK: Messages from Tern

    /// Takes a message to the agent into account, once.
    fn count(&mut self, key: &str, message: &str) {
        if !self.keys.insert(key.to_owned()) {
            return;
        }
        match Message::parse(message) {
            Some(Message::Request { id, method, params }) => {
                let Some(request) = self.start(&method, &params) else {
                    return;
                };
                if let Value::String(id) = id {
                    self.requests.insert(id, request);
                }
            }
            Some(Message::Response { .. }) => self.settle(key),
            Some(Message::Notification { .. }) | None => {}
        }
    }

    fn start(&mut self, method: &str, params: &Value) -> Option<Request> {
        let text = |name: &str| params[name].as_str().map(str::to_owned);
        match method {
            INITIALIZE => Some(Request::Initialize),
            NEW_SESSION | LOAD_SESSION => {
                self.clear();
                self.state.problem = None;
                self.state.folder = text("cwd");
                self.state.session_id = text("sessionId");
                Some(if method == NEW_SESSION {
                    Request::New
                } else {
                    Request::Load
                })
            }
            LIST_SESSIONS => Some(Request::List { page: None }),
            PROMPT => {
                self.plan = None;
                self.state.problem = None;
                let parts = params["prompt"].as_array().into_iter().flatten();
                let texts: Vec<_> = parts
                    .filter_map(|part| parse::<ContentBlock>(part.clone()))
                    .map(|part| tool::text(&part))
                    .collect();
                self.add(Content::User {
                    text: texts.join("\n"),
                });
                Some(Request::Prompt)
            }
            SET_MODE => Some(Request::SetMode(text("modeId")?)),
            SET_OPTION => Some(Request::SetOption),
            _ => None,
        }
    }

    /// Forgets the items, for a session that brings its own.
    fn clear(&mut self) {
        self.is_reset |= !self.items.is_empty();
        self.items.clear();
        self.changed_items.clear();
        self.message_id = None;
        self.plan = None;
        self.tools.clear();
    }

    /// Removes a permission that is no longer needed.
    fn settle(&mut self, key: &str) {
        let count = self.permissions.len();
        self.permissions
            .retain(|waiting| waiting.permission.id != key);
        self.permissions_changed |= self.permissions.len() != count;
    }

    // MARK: Messages from the agent

    fn handle(&mut self, message: Message) {
        match message {
            Message::Response { id, result } => {
                let request = id.as_str().and_then(|id| self.requests.remove(id));
                if let Some(id) = id.as_str() {
                    self.unconfirmed.retain(|sent| sent.key != id);
                    if self.sending.as_deref() == Some(id) {
                        self.has_prompt();
                    }
                }
                if let Some(request) = request {
                    self.finish(request, result);
                }
            }
            Message::Request { id, method, params } if method == REQUEST_PERMISSION => {
                self.ask(&id, params);
            }
            Message::Request { id, method, .. } => {
                let key = self.answer_key(&id);
                self.unknown.push(Unknown { key, id, method });
            }
            Message::Notification { method, params } if method == UPDATE => {
                if let Some(notification) = parse::<SessionNotification>(params) {
                    // Agents also tell about the sessions of their subagents.
                    let session = self.state.session_id.as_deref();
                    if session.is_none_or(|session| *session == *notification.session_id.0) {
                        self.update(notification.update);
                    }
                }
            }
            Message::Notification { .. } => {}
        }
    }

    fn finish(&mut self, request: Request, result: Result<Value, Failure>) {
        match (request, result) {
            (Request::Initialize, Ok(result)) => match parse::<InitializeResponse>(result) {
                Some(response) if response.protocol_version == ProtocolVersion::V1 => {
                    self.meet(response);
                }
                _ => {
                    self.state.problem = Some(Problem {
                        kind: ProblemKind::Unsupported,
                        message: String::new(),
                    });
                }
            },
            (Request::New, Ok(result)) => match parse::<NewSessionResponse>(result) {
                Some(response) => {
                    self.state.session_id = Some(response.session_id.0.to_string());
                    self.set_options(response.config_options, response.modes);
                }
                None => self.state.problem = Some(Problem::unexplained()),
            },
            (Request::Load, Ok(result)) => {
                // Some agents answer with nothing.
                let response = parse(result).unwrap_or_else(LoadSessionResponse::new);
                self.set_options(response.config_options, response.modes);
                self.stop_tools();
            }
            (Request::New | Request::Load, Err(failure)) => {
                self.state.session_id = None;
                self.state.problem = Some(failure.into());
            }
            (Request::Initialize, Err(failure)) => self.state.problem = Some(failure.into()),
            (Request::List { page: Some(page) }, result) => {
                let response = result.ok().and_then(parse::<ListSessionsResponse>);
                self.receive_sessions(page, response);
            }
            (Request::Prompt, result) => self.end_turn(result),
            (Request::SetMode(mode), Ok(_)) => self.set_mode(&mode),
            (Request::SetOption, Ok(result)) => {
                if let Some(response) = parse::<SetSessionConfigOptionResponse>(result) {
                    self.set_options(Some(response.config_options), None);
                }
            }
            (Request::SetMode(_) | Request::SetOption, Err(_)) => {
                // The app may show the new choice already.
                self.options_changed = true;
            }
            (Request::List { page: None }, _) => {}
        }
    }

    fn meet(&mut self, response: InitializeResponse) {
        self.is_initialized = true;
        let capabilities = response.agent_capabilities;
        self.state.can_load = capabilities.load_session;
        self.state.can_list = capabilities.session_capabilities.list.is_some();
        if let Some(info) = response.agent_info {
            self.state.agent_name = Some(info.title.unwrap_or(info.name));
            self.state.agent_version = Some(info.version);
        }
        let sign_in = response.auth_methods.into_iter().filter_map(|method| {
            Some(match method {
                AuthMethod::Terminal(method) => SignIn {
                    name: method.name,
                    description: method.description,
                    arguments: method.args,
                },
                AuthMethod::Agent(method) => SignIn {
                    name: method.name,
                    description: method.description,
                    arguments: Vec::new(),
                },
                _ => return None,
            })
        });
        self.state.sign_in = sign_in.collect();
    }

    fn receive_sessions(&mut self, page: usize, response: Option<ListSessionsResponse>) {
        let response = response.unwrap_or_else(|| ListSessionsResponse::new(Vec::new()));
        let is_subagent = |meta: Option<&Map<String, Value>>| {
            let child = meta.and_then(|meta| meta.get("opencode/child-session"));
            child.is_some_and(|child| !matches!(child, Value::Null | Value::Bool(false)))
        };
        let sessions = response.sessions.into_iter();
        let sessions: Vec<_> = sessions
            .filter(|session| !is_subagent(session.meta.as_ref()))
            .map(|session| Session {
                id: session.session_id.0.to_string(),
                folder: session.cwd.to_string_lossy().into_owned(),
                title: session.title.filter(|title| !title.trim().is_empty()),
                updated_at: session.updated_at,
            })
            .collect();
        let next = response.next_cursor.filter(|_| page + 1 < PAGE_LIMIT);
        self.changes.push(Change::Sessions {
            sessions,
            is_first: page == 0,
            is_last: next.is_none(),
        });
        if next.is_some() {
            self.list(page + 1, next);
        }
    }

    fn end_turn(&mut self, result: Result<Value, Failure>) {
        self.stop_tools();
        self.permissions_changed |= !self.permissions.is_empty();
        self.permissions.clear();
        match result {
            Ok(result) => {
                let reason = match result["stopReason"].as_str() {
                    Some("end_turn") | None => return,
                    Some("cancelled") => StopReason::Cancelled,
                    Some("max_tokens") => StopReason::MaxTokens,
                    Some("max_turn_requests") => StopReason::MaxRequests,
                    Some("refusal") => StopReason::Refusal,
                    Some(_) => StopReason::Other,
                };
                self.add(Content::Stopped { reason });
            }
            Err(failure) => {
                self.add(Content::Failed {
                    message: failure.message.clone(),
                });
                let problem = Problem::from(failure);
                if problem.kind == ProblemKind::SignIn {
                    self.state.problem = Some(problem);
                }
            }
        }
    }

    /// Marks what still runs as stopped, since nothing goes on after the end of a turn.
    fn stop_tools(&mut self) {
        for item in &mut self.items {
            if let Content::Tool(tool) = &mut item.content
                && matches!(tool.status, Status::Pending | Status::Running)
            {
                tool.status = Status::Stopped;
                self.changed_items.insert(item.id);
            }
        }
    }

    /// The key for the answer to a request that the agent just made with the ID `id`.
    ///
    /// Every Tern that reads the log comes to the same, so only the first answer counts.
    fn answer_key(&mut self, id: &Value) -> String {
        let id = id.to_string();
        let hex: String = id.bytes().map(|byte| format!("{byte:02x}")).collect();
        let count = self.asked.entry(id).or_default();
        *count += 1;
        match *count {
            1 => format!("answer-{hex}"),
            count => format!("answer-{hex}-{count}"),
        }
    }

    fn ask(&mut self, id: &Value, mut params: Value) {
        self.has_prompt();
        let mut permission = Permission {
            id: self.answer_key(id),
            tool: Tool::default(),
            input: None,
            options: Vec::new(),
        };
        // One at a time, so that an option of a new kind is still there to choose.
        let options = params.get_mut("options").and_then(Value::as_array_mut);
        let options = options.map(mem::take);
        for mut option in options.unwrap_or_default() {
            let kind = match parse::<AcpPermissionOption>(option.clone()).map(|option| option.kind)
            {
                Some(PermissionOptionKind::AllowOnce) => PermissionKind::AllowOnce,
                Some(PermissionOptionKind::AllowAlways) => PermissionKind::AllowAlways,
                Some(PermissionOptionKind::RejectOnce) => PermissionKind::RejectOnce,
                Some(PermissionOptionKind::RejectAlways) => PermissionKind::RejectAlways,
                _ => PermissionKind::Other,
            };
            if let Some(Value::String(id)) = option.get_mut("optionId").map(Value::take) {
                let name = option["name"].as_str().unwrap_or(&id).to_owned();
                permission.options.push(PermissionOption { id, name, kind });
            }
        }
        let input = &params["toolCall"]["rawInput"];
        if input.as_object().is_some_and(|input| !input.is_empty()) {
            permission.input = serde_json::to_string_pretty(input).ok();
        }
        let call = params.get_mut("toolCall").map(Value::take);
        if let Some(call) = call.and_then(parse::<ToolCallUpdate>) {
            // Another session's tool, a subagent's, isn't part of this conversation.
            let session = params["sessionId"].as_str();
            if session == self.state.session_id.as_deref() {
                let index = self.update_tool(call);
                if let Content::Tool(tool) = &self.items[index].content {
                    permission.tool = (**tool).clone();
                }
            } else {
                let folder = self.state.folder.as_deref();
                permission.tool.update(call.fields, folder);
            }
        }
        self.permissions.push(Waiting {
            permission,
            request_id: id.clone(),
        });
        self.permissions_changed = true;
    }

    fn update(&mut self, update: SessionUpdate) {
        if matches!(
            update,
            SessionUpdate::UserMessageChunk(_)
                | SessionUpdate::AgentMessageChunk(_)
                | SessionUpdate::AgentThoughtChunk(_)
                | SessionUpdate::ToolCall(_)
                | SessionUpdate::ToolCallUpdate(_)
                | SessionUpdate::Plan(_)
        ) {
            self.has_prompt();
        }
        match update {
            SessionUpdate::UserMessageChunk(chunk) => {
                // Some agents repeat what they were just asked, and Tern knows that.
                if !self.is_working() {
                    self.add_text(&chunk, |text| Content::User { text });
                }
            }
            SessionUpdate::AgentMessageChunk(chunk) => {
                self.add_text(&chunk, |text| Content::Agent { text });
            }
            SessionUpdate::AgentThoughtChunk(chunk) => {
                self.add_text(&chunk, |text| Content::Thought { text });
            }
            SessionUpdate::ToolCall(call) => {
                self.update_tool(call.into());
            }
            SessionUpdate::ToolCallUpdate(call) => {
                self.update_tool(call);
            }
            SessionUpdate::Plan(plan) => {
                let entries = plan.entries.into_iter().map(|entry| PlanEntry {
                    text: entry.content,
                    status: match entry.status {
                        PlanEntryStatus::InProgress => Status::Running,
                        PlanEntryStatus::Completed => Status::Done,
                        PlanEntryStatus::Pending | _ => Status::Pending,
                    },
                });
                let content = Content::Plan {
                    entries: entries.collect(),
                };
                if let Some(index) = self.plan {
                    self.items[index].content = content;
                    self.changed_items.insert(index);
                } else {
                    self.plan = Some(self.add(content));
                }
            }
            SessionUpdate::AvailableCommandsUpdate(update) => {
                let commands = update.available_commands.into_iter();
                let commands = commands.map(|command| Command {
                    name: command.name,
                    description: command.description,
                    hint: match command.input {
                        Some(AvailableCommandInput::Unstructured(input)) => Some(input.hint),
                        _ => None,
                    },
                });
                self.changes
                    .retain(|change| !matches!(change, Change::Commands { .. }));
                self.changes.push(Change::Commands {
                    commands: commands.collect(),
                });
            }
            SessionUpdate::CurrentModeUpdate(update) => self.set_mode(&update.current_mode_id.0),
            SessionUpdate::ConfigOptionUpdate(update) => {
                self.set_options(Some(update.config_options), None);
            }
            SessionUpdate::SessionInfoUpdate(update) => {
                if let Some(title) = update.title.value() {
                    self.state.title = Some(title.clone());
                }
            }
            SessionUpdate::UsageUpdate(update) => {
                self.changes
                    .retain(|change| !matches!(change, Change::Usage { .. }));
                self.changes.push(Change::Usage {
                    used: update.used,
                    size: update.size,
                });
            }
            SessionUpdate::PlanUpdate(_)
            | SessionUpdate::PlanRemoved(_)
            | SessionUpdate::Notice(_)
            | SessionUpdate::CompactionUpdate(_)
            | SessionUpdate::CompactionSummaryChunk(_)
            | SessionUpdate::SubagentUpdate(_)
            | SessionUpdate::SessionMessage(_)
            | SessionUpdate::SessionMessageChunk(_)
            | _ => {}
        }
    }

    // MARK: The parts of the conversation

    fn add(&mut self, content: Content) -> usize {
        let id = self.items.len();
        self.items.push(Item { id, content });
        self.changed_items.insert(id);
        self.message_id = None;
        id
    }

    /// Adds a piece of text to the last item, if that's the same message, or else starts one.
    fn add_text(&mut self, chunk: &ContentChunk, new: impl FnOnce(String) -> Content) {
        let content = new(tool::text(&chunk.content));
        let message_id = chunk.message_id.as_ref().map(|id| id.0.to_string());
        if message_id == self.message_id
            && let Some(last) = self.items.last_mut()
            && let (Content::User { text }, Content::User { text: more })
            | (Content::Agent { text }, Content::Agent { text: more })
            | (Content::Thought { text }, Content::Thought { text: more }) =
                (&mut last.content, &content)
        {
            text.push_str(more);
            self.changed_items.insert(last.id);
            return;
        }
        self.add(content);
        self.message_id = message_id;
    }

    /// Takes in what's new about a tool, and returns the index of its item.
    fn update_tool(&mut self, call: ToolCallUpdate) -> usize {
        let id = call.tool_call_id.0.to_string();
        let index = match self.tools.get(&id) {
            Some(&index) => index,
            None => {
                let index = self.add(Content::Tool(Box::default()));
                self.tools.insert(id, index);
                index
            }
        };
        if let Content::Tool(tool) = &mut self.items[index].content {
            tool.update(call.fields, self.state.folder.as_deref());
        }
        self.changed_items.insert(index);
        index
    }

    fn set_options(
        &mut self,
        options: Option<Vec<SessionConfigOption>>,
        modes: Option<SessionModeState>,
    ) {
        let options = options.unwrap_or_default();
        self.options = options.into_iter().filter_map(config_option).collect();
        let mut known = self.options.iter();
        let has_mode = known.any(|option| option.category == Category::Mode);
        // Agents that know both send the modes for older clients.
        if let Some(modes) = modes.filter(|_| !has_mode) {
            let choices = modes.available_modes.into_iter().map(|mode| Choice {
                value: mode.id.0.to_string(),
                name: mode.name,
                description: mode.description,
                group: None,
            });
            let option = ConfigOption {
                id: MODE_OPTION.to_owned(),
                name: "Mode".to_owned(),
                description: None,
                category: Category::Mode,
                value: modes.current_mode_id.0.to_string(),
                choices: choices.collect(),
                is_toggle: false,
            };
            self.options.insert(0, option);
        }
        self.options_changed = true;
    }

    fn set_mode(&mut self, mode: &str) {
        let mut options = self.options.iter_mut();
        if let Some(option) = options.find(|option| option.category == Category::Mode) {
            option.value = mode.to_owned();
            self.options_changed = true;
        }
    }

    // MARK: The app

    fn is_working(&self) -> bool {
        let mut requests = self.requests.values();
        requests.any(|request| *request == Request::Prompt)
    }

    fn phase(&self) -> Phase {
        let is_opening = |request: &Request| matches!(request, Request::New | Request::Load);
        if !self.is_initialized {
            Phase::Starting
        } else if !self.permissions.is_empty() {
            Phase::NeedsYou
        } else if self.opening.is_some() || self.requests.values().any(is_opening) {
            Phase::Opening
        } else if self.state.session_id.is_none() {
            Phase::Idle
        } else if self.is_working() {
            Phase::Working
        } else {
            Phase::Ready
        }
    }

    /// Takes what the app doesn't know yet.
    ///
    /// That is nothing until the past is read: what the agent waited for then may have been
    /// answered long ago.
    ///
    /// An agent that loads a session tells all of its items again. They stay in here until that's
    /// over, so that the app doesn't show a conversation that empties and fills up again.
    #[must_use]
    pub fn take_changes(&mut self) -> Vec<Change> {
        if !self.is_caught_up {
            return Vec::new();
        }
        let mut changes = Vec::new();
        if self.phase() != Phase::Opening {
            if mem::take(&mut self.is_reset) {
                changes.push(Change::Reset);
            }
            let items = mem::take(&mut self.changed_items);
            changes.extend(items.iter().map(|&id| Change::Item(self.items[id].clone())));
        }
        if mem::take(&mut self.permissions_changed) {
            let waiting = self.permissions.iter();
            changes.push(Change::Permissions {
                permissions: waiting.map(|waiting| waiting.permission.clone()).collect(),
            });
        }
        if mem::take(&mut self.options_changed) {
            changes.push(Change::Options {
                options: self.options.clone(),
            });
        }
        changes.append(&mut self.changes);
        if !self.received.is_empty() {
            let prompts = mem::take(&mut self.received);
            changes.push(Change::Received { prompts });
        }
        self.state.phase = self.phase();
        if self.known_state.as_ref() != Some(&self.state) {
            changes.push(Change::State(self.state.clone()));
            self.known_state = Some(self.state.clone());
        }
        changes.extend(self.caught_up.take());
        changes
    }
}

impl Problem {
    /// The agent's answer makes no sense.
    fn unexplained() -> Self {
        Self {
            kind: ProblemKind::Failed,
            message: String::new(),
        }
    }
}

impl From<Failure> for Problem {
    fn from(failure: Failure) -> Self {
        let is_held = failure.data.pointer("/_meta/fx/holderPid").is_some();
        let is_busy = is_held || failure.message.to_lowercase().contains("session is busy");
        Self {
            kind: if failure.code == rpc::AUTHENTICATION_REQUIRED {
                ProblemKind::SignIn
            } else if is_busy {
                ProblemKind::Busy
            } else {
                ProblemKind::Failed
            },
            message: failure.message,
        }
    }
}

fn config_option(option: SessionConfigOption) -> Option<ConfigOption> {
    let category = match option.category {
        Some(SessionConfigOptionCategory::Mode) => Category::Mode,
        Some(SessionConfigOptionCategory::Model) => Category::Model,
        Some(SessionConfigOptionCategory::ThoughtLevel) => Category::Effort,
        Some(
            SessionConfigOptionCategory::ModelConfig
            | SessionConfigOptionCategory::Speed
            | SessionConfigOptionCategory::Other(_)
            | _,
        )
        | None => Category::Other,
    };
    let choice = |option: SessionConfigSelectOption, group: Option<&str>| Choice {
        value: option.value.0.to_string(),
        name: option.name,
        description: option.description,
        group: group.map(str::to_owned),
    };
    let (value, choices, is_toggle) = match option.kind {
        SessionConfigKind::Select(select) => {
            let choices = match select.options {
                SessionConfigSelectOptions::Ungrouped(options) => {
                    let options = options.into_iter();
                    options.map(|option| choice(option, None)).collect()
                }
                SessionConfigSelectOptions::Grouped(groups) => {
                    let groups = groups.into_iter();
                    let choices = groups.flat_map(|group| {
                        let options = group.options.into_iter();
                        options.map(move |option| choice(option, Some(&group.name)))
                    });
                    choices.collect()
                }
                _ => return None,
            };
            (select.current_value.0.to_string(), choices, false)
        }
        SessionConfigKind::Boolean(toggle) => (toggle.current_value.to_string(), Vec::new(), true),
        _ => return None,
    };
    Some(ConfigOption {
        id: option.id.0.to_string(),
        name: option.name,
        description: option.description,
        category,
        value,
        choices,
        is_toggle,
    })
}

#[cfg(test)]
mod tests {
    use std::{env, fs};

    use super::super::changes::{Closed, ToolKind};
    use super::super::command;
    use super::*;

    /// A message from Tern that the server keeps.
    struct Sent {
        /// How long the output was at the time.
        size: usize,
        key: String,
        message: String,
    }

    /// What the server keeps for an agent.
    #[derive(Default)]
    struct Server {
        out: String,
        sent: Vec<Sent>,
    }

    impl Server {
        /// What the script prints for somebody who attaches.
        fn transcript(&self, offset: u64) -> String {
            let sent = self.sent.iter();
            let sent: String = sent
                .map(|sent| format!("{} {} {}\n", sent.size, sent.key, sent.message))
                .collect();
            let size = self.out.len();
            let rest = &self.out[usize::try_from(offset).unwrap()..];
            format!("motd\n\n__TERN_AGENT__ sent\n{sent}__TERN_AGENT__ out {size} 7\n{rest}")
        }

        /// Takes the lines that Tern sent, each one once.
        fn take(&mut self, lines: &str) {
            for line in lines.lines() {
                let (key, message) = line.split_once(' ').unwrap();
                if self.sent.iter().all(|sent| sent.key != key) {
                    self.sent.push(Sent {
                        size: self.out.len(),
                        key: key.to_owned(),
                        message: message.to_owned(),
                    });
                }
            }
        }

        fn requests(&self, method: &str) -> Vec<Value> {
            let sent = self.sent.iter();
            sent.map(|sent| -> Value { serde_json::from_str(&sent.message).unwrap() })
                .filter(|message| message["method"] == method)
                .collect()
        }
    }

    /// All that the app sees.
    #[derive(Debug, PartialEq)]
    struct View {
        items: Vec<Item>,
        permissions: Vec<Permission>,
        options: Vec<ConfigOption>,
        state: State,
    }

    /// Tern with an agent that is on a server.
    struct Chat {
        tern: Conversation,
        server: Server,
        /// All that the app learned.
        changes: Vec<Change>,
    }

    impl Chat {
        fn new() -> Self {
            let mut chat = Self {
                tern: Conversation::new("a".to_owned()),
                server: Server::default(),
                changes: Vec::new(),
            };
            chat.attach();
            chat
        }

        fn attach(&mut self) {
            let offset = self.tern.attach();
            let transcript = self.server.transcript(offset);
            self.tern.receive(transcript.as_bytes());
            self.exchange();
        }

        fn exchange(&mut self) {
            self.server.take(&self.tern.take_outgoing());
            self.changes.extend(self.tern.take_changes());
        }

        /// The agent writes something.
        fn says(&mut self, message: &Value) {
            let line = format!("{message}\n");
            self.server.out += &line;
            self.tern.receive(line.as_bytes());
            self.exchange();
        }

        fn updates(&mut self, update: &Value) {
            let params = json!({"sessionId": "s1", "update": update});
            self.says(&json!({"jsonrpc": "2.0", "method": UPDATE, "params": params}));
        }

        /// The agent answers the last request for `method`.
        fn answers(&mut self, method: &str, result: &Value) {
            let id = self.server.requests(method).last().unwrap()["id"].clone();
            self.says(&json!({"jsonrpc": "2.0", "id": id, "result": result}));
        }

        fn fails(&mut self, method: &str, error: &Value) {
            let id = self.server.requests(method).last().unwrap()["id"].clone();
            self.says(&json!({"jsonrpc": "2.0", "id": id, "error": error}));
        }

        fn acts(&mut self, action: &Value) -> bool {
            let is_possible = self
                .tern
                .act(serde_json::from_value(action.clone()).unwrap());
            self.exchange();
            is_possible
        }

        /// A chat whose agent has a session and waits for a message.
        fn ready() -> Self {
            let mut chat = Self::new();
            chat.answers(INITIALIZE, &capabilities());
            assert!(chat.acts(&json!({"type": "newSession", "folder": "/home/a/project"})));
            chat.answers(NEW_SESSION, &json!({"sessionId": "s1"}));
            assert_eq!(chat.phase(), Phase::Ready);
            chat
        }

        fn phase(&self) -> Phase {
            self.tern.phase()
        }

        fn problem(&self) -> Option<ProblemKind> {
            self.tern.state.problem.as_ref().map(|problem| problem.kind)
        }

        /// All that the app sees, however it came to that.
        fn view(&self) -> View {
            let mut items: Vec<Item> = Vec::new();
            let mut permissions = Vec::new();
            let mut options = Vec::new();
            let mut state = State::default();
            for change in self.changes.clone() {
                match change {
                    Change::Reset => items.clear(),
                    Change::Item(item) if item.id < items.len() => {
                        let id = item.id;
                        items[id] = item;
                    }
                    Change::Item(item) => {
                        assert_eq!(item.id, items.len());
                        items.push(item);
                    }
                    Change::Permissions { permissions: new } => permissions = new,
                    Change::Options { options: new } => options = new,
                    Change::State(new) => state = new,
                    _ => {}
                }
            }
            View {
                items,
                permissions,
                options,
                state,
            }
        }

        /// The prompts that the app knows to have arrived.
        fn received(&self) -> Vec<&str> {
            let changes = self.changes.iter();
            let prompts = changes.filter_map(|change| match change {
                Change::Received { prompts } => Some(prompts),
                _ => None,
            });
            prompts.flatten().map(String::as_str).collect()
        }

        fn texts(&self) -> Vec<String> {
            let items = self.view().items.into_iter();
            items
                .map(|item| match item.content {
                    Content::User { text } => format!("user: {text}"),
                    Content::Agent { text } => format!("agent: {text}"),
                    Content::Thought { text } => format!("thought: {text}"),
                    Content::Plan { entries } => format!("plan: {}", entries.len()),
                    Content::Tool(tool) => format!("tool: {:?}", tool.status),
                    Content::Stopped { reason } => format!("stopped: {reason:?}"),
                    Content::Failed { message } => format!("failed: {message}"),
                })
                .collect()
        }
    }

    fn capabilities() -> Value {
        json!({
            "protocolVersion": 1,
            "agentCapabilities": {"loadSession": true, "sessionCapabilities": {"list": {}}},
            "agentInfo": {"name": "opencode", "title": "OpenCode", "version": "2.5.1"},
            "authMethods": [
                {"id": "login", "name": "Sign in", "type": "terminal", "args": ["login"]},
            ],
        })
    }

    fn text(kind: &str, message: &str, text: &str) -> Value {
        let content = json!({"type": "text", "text": text});
        json!({"sessionUpdate": kind, "messageId": message, "content": content})
    }

    fn permission_request(id: &Value) -> Value {
        let call = json!({
            "toolCallId": "t1",
            "title": "Run the tests",
            "kind": "execute",
            "status": "pending",
            "rawInput": {"command": "cargo test", "cwd": "/home/a/project"},
        });
        let options = json!([
            {"optionId": "once", "kind": "allow_once", "name": "Allow once"},
            {"optionId": "later", "kind": "ask_tomorrow", "name": "Tomorrow"},
            {"optionId": "no", "kind": "reject_once", "name": "Reject"},
        ]);
        let params = json!({"sessionId": "s1", "toolCall": call, "options": options});
        json!({"jsonrpc": "2.0", "id": id, "method": REQUEST_PERMISSION, "params": params})
    }

    fn prompt(id: &str, text: &str) -> Value {
        json!({"type": "prompt", "id": id, "text": text})
    }

    /// A turn with a bit of everything, up to a permission that the agent waits for.
    fn turn(chat: &mut Chat) {
        assert!(chat.acts(&prompt("p1", "Fix the tests")));
        chat.updates(&text("user_message_chunk", "m0", "Fix the tests"));
        chat.updates(&text("agent_thought_chunk", "m1", "Hm"));
        chat.updates(&text("agent_thought_chunk", "m1", "m."));
        chat.updates(&json!({"sessionUpdate": "plan", "entries": [
            {"content": "Look", "priority": "high", "status": "completed"},
            {"content": "Fix", "priority": "high", "status": "in_progress"},
        ]}));
        chat.updates(&text("agent_message_chunk", "m1", "I'll run them."));
        let call = json!({"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "shell"});
        chat.updates(&call);
        chat.says(&permission_request(&json!(0)));
    }

    #[test]
    fn opens_a_session_once_the_agent_is_ready() {
        let mut chat = Chat::new();
        assert_eq!(chat.phase(), Phase::Starting);
        assert_eq!(chat.server.requests(INITIALIZE).len(), 1);
        assert!(chat.acts(&json!({"type": "newSession", "folder": "/a"})));
        assert!(!chat.acts(&prompt("p0", "too early")));
        assert!(chat.server.requests(NEW_SESSION).is_empty());
        chat.answers(INITIALIZE, &capabilities());
        assert_eq!(chat.phase(), Phase::Opening);
        chat.answers(
            NEW_SESSION,
            &json!({"sessionId": "s1", "modes": {
                "currentModeId": "ask",
                "availableModes": [{"id": "ask", "name": "Ask"}, {"id": "code", "name": "Code"}],
            }}),
        );
        let View { options, state, .. } = chat.view();
        assert_eq!(state.phase, Phase::Ready);
        assert_eq!(state.agent_name.as_deref(), Some("OpenCode"));
        assert_eq!(state.sign_in[0].arguments, ["login"]);
        assert!(state.can_list && state.can_load);

        // An agent that only knows modes gets them as an option.
        let set = json!({"type": "setOption", "id": options[0].id, "value": "code"});
        assert!(chat.acts(&set));
        assert_eq!(
            chat.view().options[0].value,
            "ask",
            "until the agent agrees"
        );
        chat.answers(SET_MODE, &json!({}));
        assert_eq!(chat.view().options[0].value, "code");
    }

    #[test]
    fn a_turn_becomes_items() {
        let mut chat = Chat::ready();
        turn(&mut chat);
        assert_eq!(chat.phase(), Phase::NeedsYou);
        let expected = [
            "user: Fix the tests",
            "thought: Hmm.",
            "plan: 2",
            "agent: I'll run them.",
            "tool: Pending",
        ];
        assert_eq!(chat.texts(), expected);
        let permissions = chat.view().permissions;
        let [permission] = &permissions[..] else {
            panic!("{permissions:?}");
        };
        assert_eq!(permission.tool.command.as_deref(), Some("cargo test"));
        assert_eq!(permission.tool.kind, ToolKind::Execute);
        assert_eq!(permission.options[1].kind, PermissionKind::Other);

        let answer =
            |option| json!({"type": "answer", "permission": permission.id, "option": option});
        assert!(!chat.acts(&answer("maybe")), "not one of the options");
        assert!(chat.acts(&answer("once")));
        assert!(!chat.acts(&answer("no")), "only one answer counts");
        assert_eq!(chat.phase(), Phase::Working);
        let last = &chat.server.sent.last().unwrap().message;
        assert_eq!(
            serde_json::from_str::<Value>(last).unwrap(),
            json!({
                "jsonrpc": "2.0",
                "id": 0,
                "result": {"outcome": {"outcome": "selected", "optionId": "once"}},
            })
        );
        assert!(!chat.acts(&prompt("p2", "one turn at a time")));
        chat.answers(PROMPT, &json!({"stopReason": "end_turn"}));
        assert_eq!(chat.phase(), Phase::Ready);
        assert_eq!(
            chat.texts()[4],
            "tool: Stopped",
            "it never said that it's done"
        );
    }

    /// Whenever a connection is lost, and wherever Tern begins to read again, the app comes to see
    /// the same.
    #[test]
    fn reading_it_back_gives_the_same() {
        let mut chat = Chat::ready();
        turn(&mut chat);
        chat.acts(&json!({"type": "answer", "permission": "answer-30", "option": "once"}));
        chat.updates(&json!({
            "sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed",
        }));
        chat.updates(&text("agent_message_chunk", "m2", "They pass."));
        chat.answers(PROMPT, &json!({"stopReason": "end_turn"}));
        chat.acts(&prompt("p2", "Thanks"));
        chat.says(&permission_request(&json!("later")));
        assert_eq!(chat.phase(), Phase::NeedsYou);

        // Miri is too slow for all of them.
        let (splits, losses) = if cfg!(miri) { (997, 1499) } else { (1, 7) };
        let transcript = chat.server.transcript(0);
        for split in (0..=transcript.len()).step_by(splits) {
            let mut again = Conversation::new("b".to_owned());
            let _ = again.attach();
            let (first, second) = transcript.as_bytes().split_at(split);
            again.receive(first);
            let mut changes = again.take_changes();
            again.receive(second);
            changes.extend(again.take_changes());
            assert_eq!(again.take_outgoing(), "", "it only listens");
            let again = Chat {
                tern: again,
                server: Server::default(),
                changes,
            };
            assert_eq!(again.view(), chat.view(), "split at {split}");
        }

        // The same, after the connection was lost in the middle.
        for lost in (0..chat.server.out.len()).step_by(losses) {
            let mut again = Conversation::new("b".to_owned());
            let _ = again.attach();
            let end = transcript.len() - chat.server.out.len() + lost;
            again.receive(&transcript.as_bytes()[..end]);
            let mut changes = again.take_changes();
            let offset = again.attach();
            again.receive(chat.server.transcript(offset).as_bytes());
            changes.extend(again.take_changes());
            let again = Chat {
                tern: again,
                server: Server::default(),
                changes,
            };
            assert_eq!(again.view(), chat.view(), "lost at {lost}");
        }
    }

    #[test]
    fn sends_again_what_did_not_arrive() {
        let mut chat = Chat::ready();
        let action: Action = serde_json::from_value(prompt("p1", "Hello")).unwrap();
        assert!(chat.tern.act(action));
        let lost = chat.tern.take_outgoing();
        assert!(!lost.is_empty());
        chat.attach();
        assert_eq!(chat.server.requests(PROMPT).len(), 1, "it is there now");
        assert_eq!(chat.texts(), ["user: Hello"], "and counted once");
        chat.attach();
        assert_eq!(chat.server.requests(PROMPT).len(), 1);
        let caught_up = Change::CaughtUp {
            quiet_seconds: Some(7),
        };
        assert_eq!(chat.changes.last(), Some(&caught_up));
    }

    /// The app may end at any time, and then it only knows what it has written down.
    #[test]
    fn says_which_prompts_have_arrived() {
        let mut chat = Chat::ready();
        chat.changes.clear();
        assert!(
            !chat.acts(&prompt("a b", "Hello")),
            "the ID is part of a line"
        );
        assert!(chat.acts(&prompt("p1", "Hello")));
        chat.updates(&json!({"sessionUpdate": "usage_update", "used": 1, "size": 2}));
        assert_eq!(chat.received(), [""; 0], "that proves nothing");
        chat.updates(&text("agent_message_chunk", "m1", "Hi"));
        assert_eq!(chat.received(), ["p1"]);
        chat.answers(PROMPT, &json!({"stopReason": "end_turn"}));
        assert_eq!(chat.received(), ["p1"], "once is enough");
        assert!(chat.acts(&prompt("p2", "Bye")));
        chat.answers(PROMPT, &json!({"stopReason": "end_turn"}));
        assert_eq!(chat.received(), ["p1", "p2"], "an answer is all it takes");

        // This one gets lost with the app.
        let lost: Action = serde_json::from_value(prompt("p3", "Wait")).unwrap();
        assert!(chat.tern.act(lost));
        let mut again = Chat {
            tern: Conversation::new("b".to_owned()),
            server: mem::take(&mut chat.server),
            changes: Vec::new(),
        };
        again.attach();
        assert_eq!(again.received(), ["p1", "p2"]);
        assert!(!again.acts(&prompt("p2", "Bye")), "it's there already");
        assert!(again.acts(&prompt("p3", "Wait")));
        assert_eq!(again.server.requests(PROMPT).len(), 3);
    }

    #[test]
    fn cancelling_turns_everything_down() {
        let mut chat = Chat::ready();
        assert!(
            !chat.acts(&json!({"type": "cancel"})),
            "there is nothing to stop"
        );
        turn(&mut chat);
        assert!(chat.acts(&json!({"type": "cancel"})));
        let sent = chat.server.sent.iter().rev();
        let sent: Vec<Value> = sent
            .map(|sent| serde_json::from_str(&sent.message).unwrap())
            .collect();
        assert_eq!(sent[0]["method"], CANCEL);
        assert_eq!(sent[1]["result"]["outcome"]["outcome"], "cancelled");
        chat.answers(PROMPT, &json!({"stopReason": "cancelled"}));
        assert_eq!(chat.texts().last().unwrap(), "stopped: Cancelled");
        assert!(chat.view().permissions.is_empty());
    }

    #[test]
    fn loading_brings_the_conversation_back() {
        let mut chat = Chat::new();
        chat.answers(INITIALIZE, &capabilities());
        chat.acts(&json!({"type": "loadSession", "id": "s1", "folder": "/a"}));
        chat.updates(&text("user_message_chunk", "m1", "Hi"));
        chat.updates(&text("agent_message_chunk", "m2", "Hello"));
        chat.updates(&json!({
            "sessionUpdate": "tool_call", "toolCallId": "t1", "title": "x", "status": "in_progress",
        }));
        chat.updates(&json!({"sessionUpdate": "session_info_update", "title": "Greetings"}));
        assert!(chat.view().items.is_empty(), "not before it's complete");
        chat.answers(LOAD_SESSION, &Value::Null);
        assert_eq!(chat.texts(), ["user: Hi", "agent: Hello", "tool: Stopped"]);
        assert_eq!(chat.view().state.title.as_deref(), Some("Greetings"));
        assert_eq!(chat.phase(), Phase::Ready);
    }

    #[test]
    fn says_why_there_is_no_session() {
        for (error, kind) in [
            (
                json!({"code": -32000, "message": "Sign in"}),
                ProblemKind::SignIn,
            ),
            (
                json!({"code": -1, "message": "x", "data": {"_meta": {"fx": {"holderPid": 1}}}}),
                ProblemKind::Busy,
            ),
            (
                json!({"code": -32603, "message": "Internal"}),
                ProblemKind::Failed,
            ),
        ] {
            let mut chat = Chat::new();
            chat.answers(INITIALIZE, &capabilities());
            chat.acts(&json!({"type": "loadSession", "id": "s1", "folder": "/a"}));
            chat.fails(LOAD_SESSION, &error);
            assert_eq!(chat.problem(), Some(kind), "{error}");
            assert_eq!(chat.phase(), Phase::Idle, "{error}");
            assert!(
                chat.acts(&json!({"type": "newSession", "folder": "/a"})),
                "try again"
            );
            assert_eq!(chat.problem(), None, "{error}");
        }
        let mut chat = Chat::new();
        chat.answers(INITIALIZE, &json!({"protocolVersion": 2}));
        assert_eq!(chat.problem(), Some(ProblemKind::Unsupported));
        assert_eq!(
            chat.server.requests(INITIALIZE).len(),
            1,
            "asking again won't help"
        );
    }

    #[test]
    fn a_turn_that_fails_says_so() {
        let mut chat = Chat::ready();
        chat.acts(&prompt("p1", "Hello"));
        chat.fails(PROMPT, &json!({"code": -32000, "message": "Sign in again"}));
        assert_eq!(chat.texts(), ["user: Hello", "failed: Sign in again"]);
        assert_eq!(chat.problem(), Some(ProblemKind::SignIn));
        assert_eq!(chat.phase(), Phase::Ready);
    }

    #[test]
    fn lists_all_pages_of_sessions_but_not_those_of_subagents() {
        let mut chat = Chat::new();
        chat.acts(&json!({"type": "listSessions"}));
        chat.answers(INITIALIZE, &capabilities());
        let session = |id: &str| json!({"sessionId": id, "cwd": "/a", "title": id});
        let mut child = session("child");
        child["_meta"] = json!({"opencode/child-session": true});
        let page = json!({"sessions": [session("1"), child], "nextCursor": "more"});
        chat.answers(LIST_SESSIONS, &page);
        assert_eq!(
            chat.server.requests(LIST_SESSIONS)[1]["params"]["cursor"],
            "more"
        );
        chat.answers(
            LIST_SESSIONS,
            &json!({"sessions": [session("2"), {"broken": 1}]}),
        );
        let pages = chat.changes.iter().filter_map(|change| match change {
            Change::Sessions {
                sessions,
                is_first,
                is_last,
            } => Some((
                sessions.iter().map(|s| &s.id[..]).collect(),
                *is_first,
                *is_last,
            )),
            _ => None,
        });
        let expected: [(Vec<&str>, bool, bool); 2] =
            [(vec!["1"], true, false), (vec!["2"], false, true)];
        let pages: Vec<_> = pages.collect();
        assert_eq!(pages, expected);
    }

    #[test]
    fn gets_along_with_what_it_does_not_know() {
        let mut chat = Chat::ready();
        chat.says(&json!("nonsense"));
        chat.updates(&json!({"sessionUpdate": "hologram", "content": 1}));
        chat.says(&json!({"jsonrpc": "2.0", "id": 7, "method": "fs/read", "params": {}}));
        let answer = &chat.server.sent.last().unwrap().message;
        assert!(
            answer.contains("-32601"),
            "or the agent would wait for good: {answer}"
        );
        let count = chat.server.sent.len();
        chat.attach();
        assert_eq!(chat.server.sent.len(), count, "answered once");
        // A subagent's update isn't for this conversation, but what it waits for is.
        let update = text("agent_message_chunk", "m", "psst");
        let params = json!({"sessionId": "child", "update": update});
        chat.says(&json!({"jsonrpc": "2.0", "method": UPDATE, "params": params}));
        assert!(chat.texts().is_empty());
        let mut request = permission_request(&json!(8));
        request["params"]["sessionId"] = json!("child");
        chat.says(&request);
        assert_eq!(chat.phase(), Phase::NeedsYou);
        assert!(chat.texts().is_empty());
    }

    /// Once a request is answered, the agent may use its ID again.
    #[test]
    fn answers_every_request_with_the_same_id() {
        let mut chat = Chat::ready();
        turn(&mut chat);
        for round in 0..3 {
            assert_eq!(chat.phase(), Phase::NeedsYou, "round {round}");
            let permissions = chat.view().permissions;
            let answer =
                json!({"type": "answer", "permission": permissions[0].id, "option": "once"});
            assert!(chat.acts(&answer));
            assert_eq!(chat.phase(), Phase::Working, "round {round}");
            chat.says(&permission_request(&json!(0)));
        }
        chat.says(&json!({"jsonrpc": "2.0", "id": 7, "method": "fs/read", "params": {}}));
        chat.says(&json!({"jsonrpc": "2.0", "id": 7, "method": "fs/read", "params": {}}));

        let keys: Vec<_> = chat.server.sent.iter().map(|sent| &sent.key).collect();
        let unique: HashSet<_> = keys.iter().collect();
        assert_eq!(
            unique.len(),
            keys.len(),
            "the server skips what it has: {keys:?}"
        );
        let answers = keys.iter().filter(|key| key.starts_with("answer-"));
        assert_eq!(answers.count(), 5);

        // Another Tern comes to the same keys, so it doesn't answer again.
        let transcript = chat.server.transcript(0);
        let mut again = Conversation::new("b".to_owned());
        let _ = again.attach();
        again.receive(transcript.as_bytes());
        assert_eq!(again.take_outgoing(), "");
        assert_eq!(again.permissions, chat.tern.permissions);
        assert_eq!(again.permissions.len(), 1);
    }

    /// A panic would end the app, and do so again whenever it reads the conversation.
    #[test]
    fn survives_a_permission_request_of_the_wrong_shape() {
        for params in [
            json!([]),
            json!("a"),
            json!(1),
            json!({"options": 1, "toolCall": 1}),
            json!({"options": ["a", ["b"], 1, null], "toolCall": ["c"]}),
        ] {
            let mut chat = Chat::ready();
            chat.says(&json!({
                "jsonrpc": "2.0", "id": 1, "method": REQUEST_PERMISSION, "params": params,
            }));
            assert_eq!(chat.phase(), Phase::NeedsYou, "{params}");
            assert_eq!(chat.view().permissions[0].options, [], "{params}");
        }
    }

    /// Writes examples of everything for the Swift side, or checks that they are up to date.
    #[test]
    #[cfg_attr(miri, ignore = "needs a file outside of the crate")]
    fn changes_for_swift() {
        let mut chat = Chat::new();
        chat.answers(INITIALIZE, &capabilities());
        chat.acts(&json!({"type": "listSessions"}));
        let session = json!({
            "sessionId": "s0", "cwd": "/home/a", "title": "Old",
            "updatedAt": "2026-12-30T12:13:02Z",
        });
        chat.answers(LIST_SESSIONS, &json!({"sessions": [session]}));
        chat.acts(&json!({"type": "newSession", "folder": "/home/a/project"}));
        chat.fails(NEW_SESSION, &json!({"code": -32000, "message": "Sign in"}));
        chat.acts(&json!({"type": "newSession", "folder": "/home/a/project"}));
        let model = json!({
            "id": "model", "name": "Model", "category": "model", "type": "select",
            "currentValue": "x", "options": [{"group": "g", "name": "Lab", "options": [
                {"value": "x", "name": "X", "description": "The big one"},
            ]}],
        });
        let toggle = json!({"id": "fast", "name": "Fast", "type": "boolean", "currentValue": true});
        let options = json!([model, toggle]);
        chat.answers(
            NEW_SESSION,
            &json!({"sessionId": "s1", "configOptions": options}),
        );
        chat.updates(
            &json!({"sessionUpdate": "available_commands_update", "availableCommands": [
                {"name": "review", "description": "Review", "input": {"hint": "branch"}},
            ]}),
        );
        turn(&mut chat);
        chat.acts(&json!({"type": "answer", "permission": "answer-30", "option": "once"}));
        chat.updates(&json!({
            "sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed",
            "content": [
                {"type": "content", "content": {"type": "text", "text": "ok"}},
                {"type": "diff", "path": "/home/a/project/b", "oldText": "1\n", "newText": "2\n"},
            ],
        }));
        chat.updates(&json!({"sessionUpdate": "usage_update", "used": 38, "size": 200}));
        chat.answers(PROMPT, &json!({"stopReason": "refusal"}));
        chat.acts(&prompt("p2", "Again"));
        chat.fails(PROMPT, &json!({"code": -1, "message": "Overloaded"}));
        chat.acts(&json!({"type": "loadSession", "id": "s0", "folder": "/home/a"}));
        chat.changes.push(Change::Reset);
        chat.changes.push(Change::Closed(Closed::Exited {
            status: Some(1),
            complaint: "no luck".to_owned(),
        }));
        chat.changes.push(Change::Closed(Closed::Gone));
        chat.changes.push(Change::Closed(Closed::Taken));
        chat.changes.push(Change::Closed(Closed::Detached));

        let actions = json!([
            {"type": "newSession", "folder": "/a"},
            {"type": "loadSession", "id": "s0", "folder": "/a"},
            {"type": "listSessions"},
            {"type": "prompt", "id": "p3", "text": "Hi"},
            {"type": "cancel"},
            {"type": "answer", "permission": "answer-30", "option": "once"},
            {"type": "setOption", "id": "model", "value": "x"},
        ]);
        for action in actions.as_array().unwrap() {
            serde_json::from_value::<Action>(action.clone()).unwrap();
        }
        let program = command::Program {
            name: "fx".to_owned(),
            path: "/bin/fx".to_owned(),
        };
        let folder = command::Folder {
            path: "/a".to_owned(),
            folders: vec!["b".to_owned()],
        };
        let agent = command::Held {
            id: "one".to_owned(),
            is_running: true,
            name: "fx".to_owned(),
            folder: "/a".to_owned(),
        };
        let examples = json!({
            "changes": chat.changes,
            "actions": actions,
            "programs": [program],
            "folder": folder,
            "agents": [agent],
        });
        let examples = serde_json::to_string_pretty(&examples).unwrap() + "\n";

        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../llm-sshTests/AgentChanges.json"
        );
        if env::var_os("UPDATE_CHANGES").is_some() {
            fs::write(path, &examples).unwrap();
        }
        let known = fs::read_to_string(path).unwrap_or_default();
        assert!(
            known == examples,
            "out of date: run UPDATE_CHANGES=1 cargo test --locked changes_for_swift"
        );
    }
}
