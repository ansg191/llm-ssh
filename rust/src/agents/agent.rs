//! A connection to one agent.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::time::Duration;

use aws_lc_rs::rand::SystemRandom;
use bytes::Bytes;
use tokio::sync::Notify;
use tokio::time;

use crate::error::{Result, TernErrorCode};
use crate::ssh::{Channel, Connection, Output};
use crate::task;

use super::changes::{Action, Change, Closed};
use super::command;
use super::connection::when_there_is_room;
use super::conversation::Conversation;
use super::log::End;

/// An agent that Tern is attached to.
///
/// Dropping it only lets go of it. The agent goes on, unless it has no tmux to keep it.
pub struct Agent {
    id: String,
    connection: Arc<Connection>,
    /// Another one once the rest of an agent's output has to be asked for.
    channel: Mutex<Arc<Channel>>,
    shared: Arc<Mutex<Shared>>,
    /// Which attachment to the conversation this is.
    attachment: u64,
    /// The user did something, which may be news to the app.
    has_acted: Notify,
}

/// What goes on over several connections.
struct Shared {
    conversation: Conversation,
    /// How many times somebody attached. Only the last one may use the conversation.
    attachment: u64,
}

impl fmt::Debug for Agent {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Agent")
            .field("id", &self.id)
            .field("attachment", &self.attachment)
            .finish_non_exhaustive()
    }
}

impl Agent {
    /// Attaches to an agent. `previous` is an attachment to the same agent, to go on from there.
    pub(super) async fn open(
        connection: Arc<Connection>,
        id: String,
        previous: Option<Arc<Self>>,
    ) -> Result<Arc<Self>> {
        let shared = match previous.filter(|previous| previous.id == id) {
            Some(previous) => {
                previous.close();
                previous.shared.clone()
            }
            None => Arc::new(Mutex::new(Shared {
                conversation: Conversation::new(random_prefix()?),
                attachment: 0,
            })),
        };
        let (attachment, offset) = {
            let mut shared = shared.lock().expect("no holder panicked");
            shared.attachment += 1;
            (shared.attachment, shared.conversation.attach())
        };
        let command = command::attach(&id, offset).into_bytes();
        let channel = when_there_is_room(|| connection.exec_with_input(command.clone())).await?;
        let agent = Arc::new(Self {
            id,
            connection,
            channel: Mutex::new(Arc::new(channel)),
            shared,
            attachment,
            has_acted: Notify::new(),
        });
        task::spawn(give_signs(Arc::downgrade(&agent)));
        Ok(agent)
    }

    fn channel(&self) -> Arc<Channel> {
        self.channel.lock().expect("no holder panicked").clone()
    }

    /// The conversation, unless somebody else has attached to it since.
    fn shared(&self) -> Option<MutexGuard<'_, Shared>> {
        let shared = self.shared.lock().expect("no holder panicked");
        (shared.attachment == self.attachment).then_some(shared)
    }

    /// Changes the conversation, and sends what it comes up with.
    fn converse<F, T>(&self, change: F) -> Option<T>
    where
        F: FnOnce(&mut Conversation) -> T,
    {
        let mut shared = self.shared()?;
        let result = change(&mut shared.conversation);
        let lines = shared.conversation.take_outgoing();
        if !lines.is_empty() {
            // Still locked: the agent has to get the messages in their order.
            self.channel().write(Bytes::from(lines));
        }
        Some(result)
    }

    /// Waits for something that the app doesn't know yet. The last change is always `Closed`.
    pub async fn read(&self) -> Vec<Change> {
        loop {
            let Some(changes) = self.converse(Conversation::take_changes) else {
                return vec![Change::Closed(Closed::Detached)];
            };
            if !changes.is_empty() {
                return changes;
            }
            let channel = self.channel();
            let output = tokio::select! {
                biased;
                output = channel.read() => output,
                () = self.has_acted.notified() => continue,
            };
            if let Output::Bytes(bytes) = output {
                self.converse(|conversation| conversation.receive(&bytes));
                continue;
            }
            let end =
                self.converse(|conversation| (conversation.end(), conversation.take_changes()));
            let (end, mut changes) = end.unwrap_or_default();
            let closed = match end {
                // The rest of its output is still there.
                Some(End::Exited {
                    is_complete: false, ..
                }) => {
                    if self.attach_again().await.is_err() {
                        Closed::Detached
                    } else if changes.is_empty() {
                        continue;
                    } else {
                        return changes;
                    }
                }
                Some(End::Exited {
                    status, complaint, ..
                }) => Closed::Exited { status, complaint },
                Some(End::Gone) => Closed::Gone,
                Some(End::Taken) => Closed::Taken,
                None => Closed::Detached,
            };
            changes.push(Change::Closed(closed));
            return changes;
        }
    }

    /// Asks for the rest of what an agent wrote before it ended.
    async fn attach_again(&self) -> Result<()> {
        let offset = self
            .converse(Conversation::attach)
            .ok_or(TernErrorCode::ConnectionClosed)?;
        let command = command::attach(&self.id, offset).into_bytes();
        let channel =
            when_there_is_room(|| self.connection.exec_with_input(command.clone())).await?;
        *self.channel.lock().expect("no holder panicked") = Arc::new(channel);
        Ok(())
    }

    /// Does what the user wants. False if that isn't possible right now.
    #[must_use]
    pub fn act(&self, action: Action) -> bool {
        let is_possible = self.converse(|conversation| conversation.act(action));
        self.has_acted.notify_one();
        is_possible.unwrap_or(false)
    }

    /// False once Tern has let go of the agent, or the server has, or the connection is closed.
    #[must_use]
    pub fn is_active(&self) -> bool {
        self.channel().is_active()
    }

    /// Lets go of the agent.
    pub fn close(&self) {
        self.channel().close();
    }
}

impl Drop for Agent {
    fn drop(&mut self) {
        self.close();
    }
}

/// Tells the server now and then that Tern is still there.
async fn give_signs(agent: Weak<Agent>) {
    loop {
        time::sleep(Duration::from_secs(command::SECONDS_BETWEEN_SIGNS)).await;
        match agent.upgrade() {
            Some(agent) if agent.is_active() => agent.channel().write(Bytes::from_static(b"\n")),
            _ => break,
        }
    }
}

/// Something that no other Tern starts the IDs of its messages with.
fn random_prefix() -> Result<String> {
    use aws_lc_rs::rand::SecureRandom as _;

    let mut bytes = [0; 8];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| TernErrorCode::Internal)?;
    Ok(format!("{:016x}", u64::from_ne_bytes(bytes)))
}
