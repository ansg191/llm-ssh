//! Describes the tmux programs on a host, Tern's own tmux server, and the size of its terminals.

use std::time::Duration;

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
    /// How many lines of scrollback the terminal keeps, and so how many come back from tmux.
    pub history_lines: u32,
}
