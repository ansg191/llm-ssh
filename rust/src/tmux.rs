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
//! - `server`: describes the tmux programs on a host, and Tern's own server.
//!
//! These run them over an SSH connection:
//! - `connection`: looks for tmux, and opens, lists and ends sessions.
//! - `shell`: one shell in a session.
//! - `turns`: lets one at a time start or end something.
//!
//! From 3.7 on, tmux stops filling in a format once that has taken 100 ms, and leaves out the rest,
//! or before 3.8 at least what is nested. On a busy server this can happen to any format, and tmux
//! also reads the names in its commands as formats. So Tern has to notice when an answer or a name
//! was cut short, and try again. A plain variable that is never empty, at the end, shows that the
//! plain ones before it are complete.

mod command;
mod connection;
mod control;
mod conversation;
mod screen;
mod server;
mod shell;
mod turns;

// Miri can't run AWS-LC, which is C and assembly.
#[cfg(all(test, not(miri)))]
pub(crate) mod tests;

pub use self::command::Occupant;
pub use self::connection::Tmux;
pub use self::server::{Program, Search, Server, Size};
pub use self::shell::{Event, Shell};
