//! Shells that go on without a connection, because tmux keeps them on the server.
//!
//! Tern has a tmux server of its own on a host (`tmux -L`), so the user's sessions are never
//! listed, attached to or ended. Every shell has a session with one window and one pane.
//!
//! tmux keeps the screen and the scrollback. Plain `tmux attach` would draw all of it on the
//! terminal's alternate screen, where a prompt looks like a full-screen program and nothing scrolls
//! back. In control mode tmux passes on what the program wrote, and hands over the rest on request.
//! So the pieces are:
//! - `command`: the command lines that run on the server, and what they print.
//! - `control`: takes the protocol of control mode apart.
//! - `conversation`: what to ask tmux, and what the answers mean for the terminal.
//! - `screen`: puts a whole screen on a terminal.
//!
//! From 3.7 on, tmux stops filling in a format once that has taken 100 ms, and leaves out the rest,
//! or before 3.8 at least what is nested. On a busy server this can happen to any format, and tmux
//! also reads the names in its commands as formats. So Tern has to notice when an answer or a name
//! was cut short, and try again. A plain variable that is never empty, at the end, shows that the
//! plain ones before it are complete.
//!
//! This module runs them over an SSH connection.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::task::{Context, Poll, Waker};
use std::time::Duration;

use bytes::Bytes;
use tokio::sync::OwnedMutexGuard;
use tokio::time::{self, Instant};

use crate::error::{Error, Result, TernErrorCode};
use crate::ssh::{Channel, Connection, Output};
use crate::task;

use self::conversation::Conversation;

mod command;
mod control;
mod conversation;
mod screen;

pub use self::command::Occupant;

/// How long a session may take to start or to come back.
const START_TIME: Duration = Duration::from_secs(20);
/// How long tmux may take to list its sessions or to end some.
const ANSWER_TIME: Duration = Duration::from_secs(10);
/// How long tmux gets if it didn't answer the last time, or while somebody waits for a dialog.
const SHORT_TIME: Duration = Duration::from_secs(3);
/// How long the server may take to notice that a client is gone and to make room for a command.
const LEAVING_TIME: Duration = Duration::from_secs(2);
/// How often a session is started before Tern gives up, if the server is too busy for it.
const MOST_STARTS: usize = 5;
/// The time between two starts, for the server to do something else and to close a channel.
const START_PAUSE: Duration = Duration::from_millis(200);
/// How much of a command's output is kept. More than this isn't an answer.
const OUTPUT_LIMIT: usize = 256 * 1024;

/// A terminal's size in characters.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Size {
    pub columns: usize,
    pub rows: usize,
}

/// A tmux that was found on a server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Program {
    pub path: String,
    /// What `tmux -V` prints after the name, such as `3.2a`.
    pub version: String,
}

/// What a look for tmux found.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Search {
    /// Whether the server got to the end of the search.
    ///
    /// Some only offer a menu, whatever they're asked to run, and csh can't read the search.
    pub is_conclusive: bool,
    /// The one on the PATH, or else in a usual place.
    pub found: Option<Program>,
    /// What is at the path that the user gave, if that's a tmux.
    pub custom: Option<Program>,
}

/// Tern's own tmux server on a host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Server {
    /// Where tmux is.
    pub path: String,
    /// The name of the server's socket.
    pub socket: String,
    /// The terminal's colors as 0xRRGGBB, for programs that ask.
    pub foreground: u32,
    pub background: u32,
    /// The time between two looks at whether Tern is still there.
    ///
    /// A connection without a sign of life between two of them is over.
    pub check_interval: Duration,
}

/// What reading a shell gives.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// What the program wrote.
    Output(Vec<u8>),
    /// Replaces everything on screen and in the scrollback.
    Screen {
        /// What to print for it.
        output: Vec<u8>,
        /// The start of an escape sequence that the program hasn't finished yet. It goes to the
        /// terminal last.
        unfinished: Vec<u8>,
        /// Whether the terminal has shown all of the output so far and only needs it laid out
        /// again.
        is_redraw: bool,
    },
    /// The row that the cursor is on by now, for a terminal that has become taller.
    CursorRow(u32),
    /// The program that has the terminal, or `None` while that's the shell itself.
    Program(Option<String>),
    /// Nothing comes after this.
    Closed {
        exit_status: Option<u32>,
        /// The whole connection went away, not just this shell.
        connection_lost: bool,
    },
}

// MARK: On a connection

/// Does things with tmux over one connection.
///
/// The futures that this gives out do nothing until the first poll, with one exception: whoever has
/// to wait for a turn is in the queue from the start.
#[derive(Clone)]
pub struct Tmux {
    connection: Arc<Connection>,
    turns: Arc<Turns>,
}

/// Lets one at a time start or end something, since tmux may crash otherwise: see
/// [`Server::start_command`].
///
/// Holds when tmux last didn't answer in time, unless it has since.
type Turns = tokio::sync::Mutex<Option<Instant>>;

/// The turn of one who had to wait for it.
struct Turn {
    last_timeout: OwnedMutexGuard<Option<Instant>>,
    asked: Instant,
}

impl Turn {
    /// Fails if tmux didn't answer somebody else while this one was waiting.
    ///
    /// So when tmux hangs, one finds out, and those behind it don't try.
    fn check(&self) -> Result<()> {
        match *self.last_timeout {
            Some(last) if self.asked < last => Err(TernErrorCode::TmuxSilent.into()),
            _ => Ok(()),
        }
    }

    /// How long tmux gets, which isn't long if it didn't answer the last time.
    fn limit(&self, usual: Duration) -> Duration {
        self.last_timeout.map_or(usual, |_| SHORT_TIME)
    }

    /// Remembers whether tmux answered, for those who come later.
    fn record<T>(&mut self, result: &Result<T>) {
        match result {
            Ok(_) => *self.last_timeout = None,
            Err(e) if e.code == TernErrorCode::TmuxSilent => {
                *self.last_timeout = Some(Instant::now());
            }
            // Says nothing about tmux.
            Err(_) => {}
        }
    }
}

impl fmt::Debug for Tmux {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Tmux")
            .field("connection", &self.connection)
            .finish_non_exhaustive()
    }
}

impl Tmux {
    pub fn new(connection: Arc<Connection>) -> Self {
        Self {
            connection,
            turns: Arc::default(),
        }
    }

    /// Queues up. The turn ends when it's dropped.
    ///
    /// It's in the queue once this returns, so turns come in the order of the calls, whichever
    /// future is polled first.
    fn turn(&self) -> impl Future<Output = Turn> + Send + use<> {
        let asked = Instant::now();
        let mut lock = Box::pin(self.turns.clone().lock_owned());
        let free = lock.as_mut().poll(&mut Context::from_waker(Waker::noop()));
        async move {
            let last_timeout = match free {
                Poll::Ready(guard) => guard,
                Poll::Pending => lock.await,
            };
            Turn {
                last_timeout,
                asked,
            }
        }
    }

    /// Looks for tmux on the server, also at a path that the user gave, without starting it.
    pub fn find(
        &self,
        custom_path: &str,
        limit: Duration,
    ) -> impl Future<Output = Result<Search>> + Send + use<> {
        let command = command::find(custom_path);
        let connection = self.connection.clone();
        async move {
            let answer = run(&connection, command, limit).await?;
            Ok(command::search_result(&answer.output).unwrap_or_default())
        }
    }

    /// Attaches to a session, or makes it if it isn't there.
    ///
    /// The session exists once this is done. Dropping the future lets go of it.
    pub fn open(
        &self,
        server: &Server,
        session: &str,
        size: Size,
    ) -> impl Future<Output = Result<Arc<Shell>>> + Send + use<> {
        let command = server.start_command(session, size);
        // One look of the server's may come late, and the sign before it early.
        let seconds_between_signs = server.check_interval.as_secs() * 2 / 3;
        let session = session.to_owned();
        let connection = self.connection.clone();
        let turn = self.turn();
        async move {
            let mut turn = turn.await;
            turn.check()?;
            let limit = turn.limit(START_TIME);
            let new_conversation = || Conversation::new(&session, size, seconds_between_signs);
            let is_cut_short = |failure: &str| command::is_cut_short(failure, &session);
            let shell =
                Shell::open(&connection, &command, new_conversation, is_cut_short, limit).await;
            turn.record(&shell);
            shell
        }
    }

    /// Lists the sessions on a server, whoever made them.
    pub fn sessions(
        &self,
        server: &Server,
    ) -> impl Future<Output = Result<Vec<String>>> + Send + use<> {
        let command = server.list_command();
        let connection = self.connection.clone();
        async move {
            let answer = run(&connection, command, ANSWER_TIME).await?;
            answer.names()
        }
    }

    /// Ends sessions and what runs in them, and returns the names of those that were there.
    ///
    /// Lets go of `client` first, if there is one: that has to wait for its turn as well.
    pub fn end(
        &self,
        server: &Server,
        sessions: &[String],
        client: Option<Arc<Shell>>,
    ) -> impl Future<Output = Result<Vec<String>>> + Send + use<> {
        let command = (!sessions.is_empty()).then(|| server.end_command(sessions));
        let connection = self.connection.clone();
        let turn = self.turn();
        async move {
            let mut turn = turn.await;
            let start = Instant::now();
            if let Some(client) = &client {
                client.close();
            }
            let Some(command) = command else {
                return Ok(Vec::new());
            };
            turn.check()?;
            loop {
                match run(&connection, command.clone(), turn.limit(ANSWER_TIME)).await {
                    // At its limit of channels, a server takes the command once the client is gone.
                    Err(e)
                        if e.code == TernErrorCode::ChannelRefused
                            && client.is_some()
                            && start.elapsed() < LEAVING_TIME =>
                    {
                        time::sleep(Duration::from_millis(100)).await;
                    }
                    answer => {
                        let names = answer.and_then(|answer| answer.names());
                        turn.record(&names);
                        return names;
                    }
                }
            }
        }
    }

    /// Finds out which program has the terminal of a session.
    pub fn occupant(
        &self,
        server: &Server,
        session: &str,
    ) -> impl Future<Output = Result<Occupant>> + Send + use<> {
        let command = server.occupant_command(session);
        let connection = self.connection.clone();
        async move {
            let answer = run(&connection, command, SHORT_TIME).await?;
            command::occupant(&answer.output).ok_or_else(|| answer.failure())
        }
    }
}

/// What a command had to say.
struct Answer {
    /// The end of its output, if that got too long.
    output: String,
    exit_status: Option<u32>,
    /// It was still running when its time was up.
    timed_out: bool,
}

impl Answer {
    /// The names it printed, if it did what it should.
    fn names(&self) -> Result<Vec<String>> {
        if self.exit_status == Some(0) {
            Ok(command::names(&self.output))
        } else {
            Err(self.failure())
        }
    }

    fn failure(&self) -> Error {
        if self.timed_out {
            TernErrorCode::TmuxSilent.into()
        } else {
            TernErrorCode::TmuxFailed.into()
        }
    }
}

/// Runs a command to its end, or for as long as it may take.
async fn run(connection: &Connection, command: String, limit: Duration) -> Result<Answer> {
    let mut output = Vec::new();
    let running = async {
        let channel = connection.exec(command.into_bytes()).await?;
        loop {
            match channel.read().await {
                Output::Bytes(bytes) => {
                    output.extend_from_slice(&bytes);
                    // Not at every byte over the limit, or each would move all the others.
                    if output.len() > 2 * OUTPUT_LIMIT {
                        output.drain(..output.len() - OUTPUT_LIMIT);
                    }
                }
                Output::Closed {
                    exit_status: None, ..
                } if !connection.is_active() => {
                    return Err(Error::from(TernErrorCode::ConnectionClosed));
                }
                Output::Closed { exit_status, .. } => return Ok(exit_status),
            }
        }
    };
    let exit_status = task::within(limit, running).await;
    Ok(Answer {
        timed_out: exit_status.is_none(),
        exit_status: exit_status.transpose()?.flatten(),
        output: String::from_utf8_lossy(&output).into_owned(),
    })
}

/// Waits for something that depends on tmux, or fails once that has taken too long.
async fn answer_within<T, F>(limit: Duration, answer: F) -> Result<T>
where
    F: Future<Output = Result<T>>,
{
    task::within(limit, answer)
        .await
        .unwrap_or_else(|| Err(TernErrorCode::TmuxSilent.into()))
}

// MARK: Shells

/// A shell in a session, on a channel that runs tmux in control mode.
///
/// Dropping it only lets go of it. The shell itself goes on.
pub struct Shell {
    channel: Channel,
    conversation: Mutex<Conversation>,
}

impl fmt::Debug for Shell {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Shell")
            .field("channel", &self.channel)
            .finish_non_exhaustive()
    }
}

impl Shell {
    /// Starts tmux, again if the server was too busy, as `is_cut_short` finds out from the reason.
    ///
    /// tmux gets `limit` to answer each time, once the server runs it.
    async fn open(
        connection: &Connection,
        command: &str,
        new_conversation: impl Fn() -> Conversation,
        is_cut_short: impl Fn(&str) -> bool,
        limit: Duration,
    ) -> Result<Arc<Self>> {
        // The server may not even say that it runs it. But the way there and back can take longer
        // than a short limit, and that isn't tmux's fault.
        let shell = answer_within(START_TIME, async {
            // The client that failed before this one. It may have a session without a name, which
            // the next start ends. Until then its output needs somewhere to go, or it would hang.
            let mut failed = None;
            let mut start_count = 0;
            let mut is_busy = false;
            loop {
                let command = command.as_bytes().to_vec();
                let error = match connection.exec_with_input(command).await {
                    Ok(channel) => {
                        let shell = Self {
                            channel,
                            conversation: Mutex::new(new_conversation()),
                        };
                        match answer_within(limit, shell.wait_until_ready(connection)).await {
                            Ok(()) => return Ok(Arc::new(shell)),
                            Err(error) => {
                                failed = Some(shell);
                                error
                            }
                        }
                    }
                    Err(error) => {
                        // The server may only have room for one of them.
                        drop(failed.take());
                        error
                    }
                };
                start_count += 1;
                is_busy |= error.code == TernErrorCode::TmuxFailed && is_cut_short(&error.detail);
                let may_pass = matches!(
                    error.code,
                    TernErrorCode::TmuxFailed | TernErrorCode::ChannelRefused
                );
                if !is_busy || !may_pass || start_count == MOST_STARTS {
                    return Err(error);
                }
                time::sleep(START_PAUSE).await;
            }
        })
        .await?;
        task::spawn(tick(Arc::downgrade(&shell)));
        Ok(shell)
    }

    /// Reads until the session is there.
    async fn wait_until_ready(&self, connection: &Connection) -> Result<()> {
        loop {
            let bytes = match self.channel.read().await {
                Output::Bytes(bytes) => bytes,
                Output::Closed { .. } if !connection.is_active() => {
                    return Err(TernErrorCode::ConnectionClosed.into());
                }
                Output::Closed { .. } => {
                    let reason = self.conversation().failure_reason();
                    return Err(Error::new(TernErrorCode::TmuxFailed, reason));
                }
            };
            self.converse(|conversation| conversation.receive(&bytes));
            let conversation = self.conversation();
            if conversation.has_failed() {
                let reason = conversation.failure_reason();
                return Err(Error::new(TernErrorCode::TmuxFailed, reason));
            }
            if conversation.is_ready() {
                return Ok(());
            }
        }
    }

    fn conversation(&self) -> MutexGuard<'_, Conversation> {
        self.conversation.lock().expect("no holder panicked")
    }

    /// Changes the conversation, and sends what it comes up with.
    fn converse<F>(&self, change: F)
    where
        F: FnOnce(&mut Conversation),
    {
        let mut conversation = self.conversation();
        change(&mut conversation);
        let commands = conversation.take_commands();
        if !commands.is_empty() {
            // Still locked: tmux has to get the commands in the order of the requests.
            self.channel.write(Bytes::from(commands));
        }
    }

    /// Whether the session was there before, so that this shell isn't a new one.
    #[must_use]
    pub fn is_returning(&self) -> bool {
        self.conversation().is_returning()
    }

    /// False once Tern has let go of the shell, or tmux has, or the connection is closed.
    #[must_use]
    pub fn is_active(&self) -> bool {
        self.channel.is_active()
    }

    /// Waits for the next event. The server can only send as much as is read here.
    pub async fn read(&self) -> Event {
        loop {
            let event = self.conversation().next_event();
            if let Some(event) = event {
                if matches!(event, Event::Closed { .. }) {
                    self.close();
                }
                return event;
            }
            match self.channel.read().await {
                Output::Bytes(bytes) => self.converse(|conversation| conversation.receive(&bytes)),
                Output::Closed {
                    exit_status,
                    connection_lost,
                } => {
                    return Event::Closed {
                        exit_status,
                        connection_lost,
                    };
                }
            }
        }
    }

    /// Types something.
    pub fn write(&self, bytes: &[u8]) {
        self.converse(|conversation| conversation.send_keys(bytes));
    }

    /// Tells tmux about the terminal's new size.
    pub fn resize(&self, size: Size) {
        self.converse(|conversation| conversation.resize(size));
    }

    /// Asks for the whole screen, for a terminal that shows it differently than tmux.
    pub fn redraw(&self) {
        self.converse(Conversation::redraw);
    }

    /// Lets go of the shell: tmux sees the end of its input.
    pub fn close(&self) {
        self.channel.close();
    }
}

/// Tells a shell's conversation about every second that passes.
async fn tick(shell: Weak<Shell>) {
    loop {
        time::sleep(Duration::from_secs(1)).await;
        match shell.upgrade() {
            Some(shell) if shell.is_active() => shell.converse(Conversation::second_passed),
            _ => break,
        }
    }
}
