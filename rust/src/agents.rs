//! Coding agents on the server that speak ACP, the Agent Client Protocol.
//!
//! An agent speaks JSON-RPC on its stdin and stdout. Over a plain SSH channel, it would end with
//! the connection, and what it said last would be lost. So it runs in a tmux session on a server of
//! its own, with a pipe for its input and a file for its output, and Tern attaches to these. What
//! was sent to it is kept as well. From the two, Tern can find out the whole conversation again,
//! and whether the agent is working or waits for an answer. Without tmux, the agent does end with
//! the connection, and only its own saved session is left.
//!
//! The pieces are:
//! - `command`: the command lines that run on the server, and what they print.
//! - `log`: reads what comes over the connection, from where it was lost.
//! - `rpc`: takes the messages apart.
//! - `conversation`: what the messages mean, and what to send.
//! - `tool` and `diff`: what an agent does, the way people read it.
//! - `changes`: what the app learns about it, and what it can do.
//!
//! These run them over an SSH connection:
//! - `connection`: looks for agents, and starts, lists and stops them.
//! - `agent`: an attached agent.

mod agent;
mod changes;
mod command;
mod connection;
mod conversation;
mod diff;
mod log;
mod rpc;
mod tool;

// Miri can't run AWS-LC, which is C and assembly.
#[cfg(all(test, not(miri)))]
pub(crate) mod tests;

pub use self::agent::Agent;
pub use self::changes::Action;
pub use self::command::{Start, Tmux};
pub use self::connection::Agents;
