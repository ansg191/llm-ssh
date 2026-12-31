//! Reads what the server prints while Tern is attached to an agent.
//!
//! That is, one after the other: anything that the user's startup files print, all that was sent to
//! the agent so far, and its output from an offset on. The output is a file that only grows, so the
//! offset after the last whole line is all it takes to go on after a lost connection.
//!
//! Every message that was sent comes with the length that the output had then. So the messages come
//! out of here in their places between the lines of the output, as if Tern had been there.

use std::collections::VecDeque;

use crate::error;

use super::command;

/// What the server had to say next.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Piece {
    /// Something that was sent to the agent, by this Tern or another.
    Sent { key: String, message: String },
    /// A line that the agent wrote.
    Line(String),
    /// That was all there was when Tern attached. What follows is new.
    CaughtUp {
        /// How many seconds ago the agent wrote something, if the server can tell.
        quiet_for: Option<u64>,
    },
}

/// Why the server has nothing more to say.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum End {
    /// There is no such agent any more.
    Gone,
    /// Somebody else has attached to it.
    Taken,
    /// The agent has ended.
    Exited {
        status: Option<i32>,
        /// Whether all of its output was read. If not, the rest is still there.
        is_complete: bool,
        /// The end of what it wrote to stderr.
        complaint: String,
    },
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
enum Stage {
    /// Before the first line that is from the script.
    #[default]
    Greeting,
    Sent,
    Output,
    Ended(End),
}

#[derive(Debug)]
struct Sent {
    /// How long the output was at the time.
    size: u64,
    key: String,
    message: String,
}

/// The position in an agent's output, over any number of connections.
#[derive(Debug, Default)]
pub struct Log {
    /// Where the next line of the output starts.
    offset: u64,
    /// Where the one before it started.
    last_start: u64,
    stage: Stage,
    /// The start of a line. The first `searched` bytes have no line break in them.
    buffer: Vec<u8>,
    searched: usize,
    /// What was sent and has its place further on.
    sent: VecDeque<Sent>,
    /// How long the output was when Tern attached, until that much was read.
    goal: Option<u64>,
    quiet_for: Option<u64>,
}

impl Log {
    /// Gets ready for a new connection, and returns the offset to attach at.
    #[must_use]
    pub fn attach(&mut self) -> u64 {
        *self = Self {
            offset: self.offset,
            last_start: self.offset,
            ..Self::default()
        };
        self.offset
    }

    /// Takes what came over the connection.
    #[must_use]
    pub fn receive(&mut self, bytes: &[u8]) -> Vec<Piece> {
        self.buffer.extend_from_slice(bytes);
        let mut pieces = Vec::new();
        let mut start = 0;
        // What an agent complains about can be anything, so it's no longer read line by line.
        while !matches!(self.stage, Stage::Ended(_)) {
            let Some(length) = self.buffer[start + self.searched..]
                .iter()
                .position(|&byte| byte == b'\n')
            else {
                self.searched = self.buffer.len() - start;
                break;
            };
            let end = start + self.searched + length;
            let line = String::from_utf8_lossy(&self.buffer[start..end]).into_owned();
            let size = end + 1 - start;
            start = end + 1;
            self.searched = 0;
            self.receive_line(line, size as u64, &mut pieces);
        }
        self.buffer.drain(..start);

        let received = self.offset + self.buffer.len() as u64;
        if self.stage == Stage::Output && self.goal.is_some_and(|goal| received >= goal) {
            self.goal = None;
            self.give_sent(u64::MAX, &mut pieces);
            pieces.push(Piece::CaughtUp {
                quiet_for: self.quiet_for,
            });
        }
        pieces
    }

    fn receive_line(&mut self, line: String, size: u64, pieces: &mut Vec<Piece>) {
        let marked = command::marked(&line);
        if marked == Some("gone") {
            self.stage = Stage::Ended(End::Gone);
            return;
        }
        match self.stage {
            Stage::Greeting if marked == Some("sent") => self.stage = Stage::Sent,
            Stage::Sent => {
                if let Some(numbers) = marked.and_then(|line| line.strip_prefix("out ")) {
                    let mut numbers = numbers.split(' ').map(|number| number.parse().ok());
                    self.goal = Some(numbers.next().flatten().unwrap_or(0));
                    self.quiet_for = numbers.next().flatten();
                    self.stage = Stage::Output;
                } else {
                    self.sent.extend(sent(&line));
                }
            }
            Stage::Output => {
                if let Some(numbers) = marked.and_then(|line| line.strip_prefix("exit ")) {
                    self.exit(numbers, pieces);
                } else if marked == Some("taken") {
                    // As in `exit`, the line break before this may have cut a line short.
                    self.offset = self.last_start;
                    self.stage = Stage::Ended(End::Taken);
                } else {
                    self.give_sent(self.offset, pieces);
                    self.last_start = self.offset;
                    self.offset += size;
                    pieces.push(Piece::Line(line));
                }
            }
            Stage::Greeting | Stage::Ended(_) => {}
        }
    }

    /// Reads how the agent ended, and goes back to where the output has to go on, if at all.
    fn exit(&mut self, numbers: &str, pieces: &mut Vec<Piece>) {
        let mut numbers = numbers.split(' ');
        let status: Option<i32> = numbers.next().and_then(|status| status.parse().ok());
        let size: Option<u64> = numbers.next().and_then(|size| size.parse().ok());
        // The line break before this line is from the script. Without it, the last line may be only
        // the start of one.
        let read = self.offset.saturating_sub(1);
        self.offset = self.last_start;
        let is_complete = size.is_none_or(|size| read >= size);
        if is_complete {
            self.give_sent(u64::MAX, pieces);
            // All of it may have come at once.
            if self.goal.take().is_some() {
                pieces.push(Piece::CaughtUp {
                    quiet_for: self.quiet_for,
                });
            }
        }
        self.stage = Stage::Ended(End::Exited {
            status,
            is_complete,
            complaint: String::new(),
        });
    }

    fn give_sent(&mut self, offset: u64, pieces: &mut Vec<Piece>) {
        while let Some(sent) = self.sent.pop_front_if(|sent| sent.size <= offset) {
            pieces.push(Piece::Sent {
                key: sent.key,
                message: sent.message,
            });
        }
    }

    /// Why nothing more comes, once the connection to the script is closed. `None` if the script
    /// didn't say.
    #[must_use]
    pub fn end(&self) -> Option<End> {
        let Stage::Ended(end) = &self.stage else {
            return None;
        };
        let mut end = end.clone();
        if let End::Exited { complaint, .. } = &mut end {
            *complaint = last_words(&String::from_utf8_lossy(&self.buffer));
        }
        Some(end)
    }
}

/// Reads a line of what was sent.
fn sent(line: &str) -> Option<Sent> {
    let mut parts = line.splitn(3, ' ');
    Some(Sent {
        size: parts.next()?.parse().ok()?,
        key: parts.next()?.to_owned(),
        message: parts.next()?.to_owned(),
    })
}

/// The last line that says something. Most programs put the reason there.
fn last_words(complaint: &str) -> String {
    let mut lines = complaint.lines().rev().map(error::printable);
    lines.find(|line| !line.is_empty()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(text: &str) -> Piece {
        Piece::Line(text.to_owned())
    }

    fn sent(key: &str, message: &str) -> Piece {
        Piece::Sent {
            key: key.to_owned(),
            message: message.to_owned(),
        }
    }

    const TRANSCRIPT: &str = "Welcome!\n\n__TERN_AGENT__ sent\n0 a-1 {\"x\": 1}\n4 a-2 two words\n\
        12 a-3 three\n__TERN_AGENT__ out 12 240\none\ntwo\nthr\u{e9}e\nfour";

    #[test]
    fn puts_what_was_sent_in_its_place() {
        let expected = [
            sent("a-1", "{\"x\": 1}"),
            line("one"),
            sent("a-2", "two words"),
            line("two"),
            sent("a-3", "three"),
            Piece::CaughtUp {
                quiet_for: Some(240),
            },
            line("thr\u{e9}e"),
        ];
        // In two parts, split anywhere, also in the middle of a character.
        for split in 0..=TRANSCRIPT.len() {
            let mut log = Log::default();
            assert_eq!(log.attach(), 0);
            let (first, second) = TRANSCRIPT.as_bytes().split_at(split);
            let mut pieces = log.receive(first);
            pieces.extend(log.receive(second));
            let is_caught_up = |piece: &Piece| matches!(piece, Piece::CaughtUp { .. });
            // When the end was in sight depends on the split.
            assert_eq!(
                pieces.iter().filter(|piece| is_caught_up(piece)).count(),
                1,
                "split at {split}"
            );
            let lines = |pieces: &[Piece]| -> Vec<_> {
                let lines = pieces
                    .iter()
                    .filter(|piece| matches!(piece, Piece::Line(_)));
                lines.cloned().collect()
            };
            assert_eq!(lines(&pieces), lines(&expected), "split at {split}");
            assert_eq!(pieces[..4], expected[..4], "split at {split}");
            assert_eq!(log.attach(), 15, "after the last whole line");
        }
    }

    #[test]
    fn goes_on_after_the_last_whole_line() {
        let mut log = Log::default();
        let _ = log.attach();
        let _ = log.receive(b"__TERN_AGENT__ sent\n__TERN_AGENT__ out 0\none\ntw");
        assert_eq!(log.end(), None, "the connection was lost");
        assert_eq!(log.attach(), 4);
        let pieces = log.receive(b"__TERN_AGENT__ sent\n0 k m\n__TERN_AGENT__ out 8\ntwo\n");
        let caught_up = Piece::CaughtUp { quiet_for: None };
        assert_eq!(pieces, [sent("k", "m"), line("two"), caught_up]);
    }

    #[test]
    fn knows_how_an_agent_ended() {
        let exited = |is_complete, complaint: &str| End::Exited {
            status: Some(3),
            is_complete,
            complaint: complaint.to_owned(),
        };
        let mut log = Log::default();
        let _ = log.attach();
        let _ = log.receive(b"__TERN_AGENT__ sent\n__TERN_AGENT__ out 0\none\ntw");
        let _ = log.receive(b"\n__TERN_AGENT__ exit 3 6\nfirst\nno luck\n\n");
        assert_eq!(log.end(), Some(exited(/* is_complete */ true, "no luck")));

        // The script had to stop before it had passed on everything.
        let mut log = Log::default();
        let _ = log.attach();
        let _ = log.receive(b"__TERN_AGENT__ sent\n__TERN_AGENT__ out 0\none\ntw");
        let _ = log.receive(b"\n__TERN_AGENT__ exit 3 8\n");
        assert_eq!(log.end(), Some(exited(/* is_complete */ false, "")));
        assert_eq!(
            log.attach(),
            4,
            "where the line starts that wasn't complete"
        );
        let _ = log.receive(
            b"__TERN_AGENT__ sent\n__TERN_AGENT__ out 8\ntwo\n\n__TERN_AGENT__ exit 3 8\n",
        );
        assert_eq!(log.end(), Some(exited(/* is_complete */ true, "")));

        for output in ["one\ntw", "one\n"] {
            let mut log = Log::default();
            let _ = log.attach();
            let start = format!("__TERN_AGENT__ sent\n__TERN_AGENT__ out 0\n{output}");
            let _ = log.receive(start.as_bytes());
            let _ = log.receive(b"\n__TERN_AGENT__ taken\n");
            assert_eq!(log.end(), Some(End::Taken));
            assert_eq!(log.attach(), 4, "where the next line starts");
        }

        let mut log = Log::default();
        let _ = log.attach();
        assert_eq!(log.receive(b"motd\n__TERN_AGENT__ gone\n"), []);
        assert_eq!(log.end(), Some(End::Gone));
    }
}
