//! A shell in a session. It has its [`Conversation`] with tmux over an SSH channel.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::time::Duration;

use bytes::Bytes;
use tokio::time;

use crate::error::{Error, Result, TernErrorCode};
use crate::ssh::{Channel, Connection, Output};
use crate::task;

use super::conversation::Conversation;
use super::server::Size;

/// How long a session may take to start or to come back.
pub(super) const START_TIME: Duration = Duration::from_secs(20);
/// How often a session is started before Tern gives up, if the server is too busy for it.
const MOST_STARTS: usize = 5;
/// The time between two starts, for the server to do something else and to close a channel.
const START_PAUSE: Duration = Duration::from_millis(200);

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

/// Waits for something that depends on tmux, or fails once that has taken too long.
async fn answer_within<T, F>(limit: Duration, answer: F) -> Result<T>
where
    F: Future<Output = Result<T>>,
{
    task::within(limit, answer)
        .await
        .unwrap_or_else(|| Err(TernErrorCode::TmuxSilent.into()))
}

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
    pub(super) async fn open(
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
