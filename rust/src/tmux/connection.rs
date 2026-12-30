//! What Tern does with tmux over one SSH connection: looks for it, and opens, lists and ends
//! sessions.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use tokio::sync::oneshot;
use tokio::time::{self, Instant};

use crate::error::{Error, Result, TernErrorCode};
use crate::ssh::{Connection, Output};
use crate::task;

use super::command::{self, Occupant};
use super::conversation::Conversation;
use super::server::{Search, Server, Size};
use super::shell::{START_TIME, Shell};
use super::turns::{SHORT_TIME, Turns};

/// How long tmux may take to list its sessions or to end some.
const ANSWER_TIME: Duration = Duration::from_secs(10);
/// How long the server may take to notice that a client is gone and to make room for a command.
const LEAVING_TIME: Duration = Duration::from_secs(2);
/// How much of a command's output is kept. More than this isn't an answer.
const OUTPUT_LIMIT: usize = 256 * 1024;

/// Does things with tmux over one connection.
///
/// The futures that this gives out do nothing until the first poll, with two exceptions: whoever
/// has to wait for a turn is in the queue from the start, and [`finish`](Self::finish) keeps others
/// from starting.
#[derive(Debug, Clone)]
pub struct Tmux {
    connection: Arc<Connection>,
    turns: Turns,
    /// Set once nothing may start any more.
    is_finishing: Arc<AtomicBool>,
}

impl Tmux {
    #[must_use]
    pub fn new(connection: Arc<Connection>) -> Self {
        Self {
            connection,
            turns: Turns::default(),
            is_finishing: Arc::default(),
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
    /// The session exists once this is done. Dropping the future lets go of it. But if the server
    /// is starting it already, that still gets to its end first, and nobody else has a turn until
    /// then.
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
        let is_finishing = self.is_finishing.clone();
        let turn = self.turns.queue_up();
        async move {
            let mut turn = turn.await;
            if is_finishing.load(Ordering::SeqCst) {
                return Err(TernErrorCode::ConnectionClosed.into());
            }
            turn.check()?;
            let limit = turn.limit(START_TIME);
            let (done, shell) = oneshot::channel();
            task::spawn(async move {
                let new_conversation = || Conversation::new(&session, size, seconds_between_signs);
                let is_cut_short = |failure: &str| command::is_cut_short(failure, &session);
                let shell =
                    Shell::open(&connection, &command, new_conversation, is_cut_short, limit).await;
                turn.record(&shell);
                // If nobody takes it, this drops it, which closes it.
                let _ = done.send(shell);
            });
            shell
                .await
                .unwrap_or_else(|_| Err(TernErrorCode::Internal.into()))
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
        let turn = self.turns.queue_up();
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

    /// Gets ready to close the connection: waits until everything is done that was to start or end
    /// so far.
    ///
    /// From this call on, shells that aren't opening yet fail as if the connection were closed.
    /// Sessions can still be ended, but this doesn't wait for calls that come later.
    pub fn finish(&self) -> impl Future<Output = ()> + Send + use<> {
        self.is_finishing.store(true, Ordering::SeqCst);
        let turn = self.turns.queue_up();
        async move { drop(turn.await) }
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
            command::occupant(answer.trusted_output()?).ok_or_else(|| answer.failure())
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
        self.trusted_output().map(command::names)
    }

    /// What it printed, if it did what it should.
    ///
    /// Otherwise the output may only be what the user's startup files print, and that can be
    /// anything.
    fn trusted_output(&self) -> Result<&str> {
        if self.exit_status == Some(0) {
            Ok(&self.output)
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
