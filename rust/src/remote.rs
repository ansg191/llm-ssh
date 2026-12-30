//! Runs scripts on a server, whichever shell the user has there.
//!
//! Every command line parses the same in sh, bash, zsh and fish. That takes scripts without `\\`
//! and `\'`, the two escapes that fish knows in between single quotes.

use std::time::Duration;

use crate::error::{Error, Result, TernErrorCode};
use crate::ssh::{Connection, Output};
use crate::task;

/// How much of a command's output is kept. More than this isn't an answer.
const OUTPUT_LIMIT: usize = 256 * 1024;

/// Single-quotes a string, for a shell or for tmux itself.
#[must_use]
pub fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

/// The command line that runs a script with `arguments` from `$1` on.
#[must_use]
pub fn script(script: &str, arguments: &[&str]) -> String {
    let words = ["/bin/sh", "-c", &quote(script.trim_ascii()), "tern"].map(str::to_owned);
    let arguments = arguments.iter().map(|argument| quote(argument));
    let words: Vec<_> = words.into_iter().chain(arguments).collect();
    words.join(" ")
}

/// What a command had to say.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Answer {
    /// The end of its output, if that got too long.
    pub output: String,
    /// What it exited with, unless a signal ended it or it was still running.
    pub exit_status: Option<u32>,
    /// It was still running when its time was up.
    pub timed_out: bool,
}

/// Runs a command to its end, or for as long as it may take.
pub async fn run(connection: &Connection, command: String, limit: Duration) -> Result<Answer> {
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

#[cfg(test)]
pub mod tests {
    use std::fs;
    use std::process::Command;

    use super::*;

    /// Checks that scripts mean the same in every shell.
    ///
    /// In single quotes, fish changes two escapes, and the other shells don't.
    pub fn assert_portable(scripts: &[&str]) {
        for script in scripts {
            assert!(
                !script.contains(r"\\") && !script.contains(r"\'"),
                "{script}"
            );
        }
    }

    /// Checks that the sh of any system can read the scripts. ksh is the pickiest.
    pub fn assert_readable(scripts: &[&str]) {
        let shells = ["sh", "bash", "dash", "zsh", "ksh"].map(|name| format!("/bin/{name}"));
        let installed = shells.iter().filter(|shell| fs::exists(shell).unwrap());
        for shell in installed {
            for script in scripts {
                let output = Command::new(shell)
                    .args(["-n", "-c", script])
                    .output()
                    .unwrap();
                let complaint = String::from_utf8_lossy(&output.stderr);
                assert!(output.status.success(), "{shell}: {complaint}\n{script}");
            }
        }
    }

    #[test]
    fn quotes_for_every_shell() {
        assert_eq!(quote("it's"), r"'it'\''s'");
        assert_eq!(quote(""), "''");
        assert_eq!(
            script("\necho \"$1\"\n", &["it's"]),
            r#"/bin/sh -c 'echo "$1"' tern 'it'\''s'"#
        );
    }
}
