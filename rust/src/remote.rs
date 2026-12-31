//! Runs scripts on a server, whichever shell the user has there.
//!
//! Every command line parses the same in sh, bash, zsh and fish, whatever is in it: see [`quote`].

use std::time::Duration;

use crate::error::{Error, Result, TernErrorCode};
use crate::ssh::{Connection, Output};
use crate::task;

/// How much of a command's output is kept. More than this isn't an answer.
const OUTPUT_LIMIT: usize = 256 * 1024;

/// Quotes a string, for a shell or for tmux itself.
///
/// Fish knows two escapes in between single quotes, `\\` and `\'`, and the other shells don't. A
/// name from a server could use that to end the quotes. In double quotes, `\\` is the same
/// everywhere.
#[must_use]
pub fn quote(text: &str) -> String {
    let text = text.split('\'').map(|part| part.replace('\\', r#"'"\\"'"#));
    format!("'{}'", text.collect::<Vec<_>>().join(r"'\''"))
}

/// Quotes a string, but only one that needs it, for command lines that people read.
#[must_use]
pub fn quote_if_needed(text: &str) -> String {
    let is_plain = |c: char| c.is_ascii_alphanumeric() || "/._-+=:,@%".contains(c);
    if !text.is_empty() && text.chars().all(is_plain) {
        text.to_owned()
    } else {
        quote(text)
    }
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
        assert_eq!(quote(r"a\b"), r#"'a'"\\"'b'"#);
        assert_eq!(
            script("\necho \"$1\"\n", &["it's"]),
            r#"/bin/sh -c 'echo "$1"' tern 'it'\''s'"#
        );
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a shell")]
    fn nothing_gets_out_of_its_quotes() {
        let texts = [
            r"a\'; echo out; #",
            r"a\\'; echo out; #",
            r"\",
            r"it's $HOME `id` \n",
            "two\nlines\\\n",
        ];
        for shell in ["sh", "bash", "dash", "zsh", "ksh", "fish"] {
            for text in texts {
                let command = format!("printf %s {}", quote(text));
                let Ok(output) = Command::new(shell).args(["-c", &command]).output() else {
                    // Not every computer has them all.
                    continue;
                };
                assert_eq!(String::from_utf8_lossy(&output.stdout), text, "{shell}");
            }
        }
    }
}
