//! What Tern does with agents over one SSH connection: looks for them, and starts, lists, attaches
//! to and stops them.

use std::sync::Arc;
use std::time::Duration;

use tokio::time::{self, Instant};

use crate::error::{Error, Result, TernErrorCode};
use crate::remote::{self, Answer};
use crate::ssh::Connection;

use super::agent::Agent;
use super::command::{self, Folder, Held, Program, Start, StartFailure};

/// How long the server may take for something. The search starts the user's shell, which can be
/// slow.
const ANSWER_TIME: Duration = Duration::from_secs(20);
/// How long some agents may take to stop. The script gives each one a few seconds to save its work.
const STOP_TIME: Duration = Duration::from_secs(40);
/// How long the server may have no room for a channel. sshd counts a closed one until its program
/// has ended, and what reads from an agent takes a second to notice.
const FULL_TIME: Duration = Duration::from_secs(5);
/// The time until Tern asks for a channel again.
const FULL_PAUSE: Duration = Duration::from_millis(250);

/// Does things with agents over one connection. The futures do nothing until the first poll.
#[derive(Debug, Clone)]
pub struct Agents {
    connection: Arc<Connection>,
}

impl Agents {
    #[must_use]
    pub fn new(connection: Arc<Connection>) -> Self {
        Self { connection }
    }

    /// Looks for programs by their names, without starting them.
    pub fn find(
        &self,
        names: &[&str],
    ) -> impl Future<Output = Result<Vec<Program>>> + Send + use<> {
        let command = command::find(names);
        self.ask(command, ANSWER_TIME, command::programs)
    }

    /// Looks into a folder. `~` is the user's home.
    pub fn folder(&self, path: &str) -> impl Future<Output = Result<Folder>> + Send + use<> {
        let command = command::folders(path);
        let connection = self.connection.clone();
        async move {
            let answer = run(&connection, &command, ANSWER_TIME).await?;
            command::folder(&answer.output).ok_or_else(|| {
                let is_missing = answer.exit_status == Some(1);
                if is_missing {
                    TernErrorCode::FolderMissing.into()
                } else {
                    failure(&answer)
                }
            })
        }
    }

    /// Lists the agents that Tern started, on this phone or another.
    pub fn list(&self) -> impl Future<Output = Result<Vec<Held>>> + Send + use<> {
        self.ask(command::list(), ANSWER_TIME, command::held)
    }

    /// Starts an agent, and returns the full path of the folder it's in.
    pub fn start(&self, start: &Start) -> impl Future<Output = Result<String>> + Send + use<> {
        let is_valid = command::is_valid_id(&start.id);
        let command = start.command_line();
        let connection = self.connection.clone();
        async move {
            if !is_valid {
                return Err(TernErrorCode::Internal.into());
            }
            let answer = run(&connection, &command, ANSWER_TIME).await?;
            command::started(&answer.output).map_err(|error| match error {
                StartFailure::FolderMissing => TernErrorCode::FolderMissing.into(),
                StartFailure::Explained { reason } => {
                    Error::new(TernErrorCode::AgentFailed, reason)
                }
                StartFailure::Unexplained => failure(&answer),
            })
        }
    }

    /// Attaches to an agent. With an attachment from before, it goes on from there.
    ///
    /// An agent without tmux starts now, and ends with the attachment.
    pub fn open(
        &self,
        id: &str,
        previous: Option<Arc<Agent>>,
    ) -> impl Future<Output = Result<Arc<Agent>>> + Send + use<> {
        let connection = self.connection.clone();
        let id = id.to_owned();
        async move {
            if !command::is_valid_id(&id) {
                return Err(TernErrorCode::Internal.into());
            }
            Agent::open(connection, id, previous).await
        }
    }

    /// Ends agents, and deletes what the server kept of them. The agents' own sessions stay.
    pub fn stop(&self, ids: &[&str]) -> impl Future<Output = Result<()>> + Send + use<> {
        let ids = ids.iter().copied();
        let ids: Vec<_> = ids.filter(|id| command::is_valid_id(id)).collect();
        let has_stopped = |output: &str| command::have_stopped(output).then_some(());
        self.ask(command::stop(&ids), STOP_TIME, has_stopped)
    }

    /// Runs a script and reads its answer, which is `None` if the script didn't get to its end.
    fn ask<T, F>(
        &self,
        command: String,
        limit: Duration,
        read: F,
    ) -> impl Future<Output = Result<T>> + Send + use<T, F>
    where
        F: FnOnce(&str) -> Option<T> + Send,
    {
        let connection = self.connection.clone();
        async move {
            let answer = run(&connection, &command, limit).await?;
            read(&answer.output).ok_or_else(|| failure(&answer))
        }
    }
}

/// Runs a script once the server has room for it.
async fn run(connection: &Connection, command: &str, limit: Duration) -> Result<Answer> {
    when_there_is_room(|| remote::run(connection, command.to_owned(), limit)).await
}

/// Does something that needs a channel, again and again while the server refuses to open one.
///
/// That's safe to repeat, since nothing runs without a channel.
pub(super) async fn when_there_is_room<T, F>(mut attempt: impl FnMut() -> F) -> Result<T>
where
    F: Future<Output = Result<T>>,
{
    let start = Instant::now();
    loop {
        match attempt().await {
            Err(error)
                if error.code == TernErrorCode::ChannelRefused && start.elapsed() < FULL_TIME =>
            {
                time::sleep(FULL_PAUSE).await;
            }
            result => return result,
        }
    }
}

/// Why a script has no answer, as far as that is known.
fn failure(answer: &Answer) -> Error {
    if answer.timed_out {
        TernErrorCode::AgentSilent.into()
    } else {
        TernErrorCode::AgentFailed.into()
    }
}
