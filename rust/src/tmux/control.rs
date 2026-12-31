//! Reads what tmux prints in control mode (`tmux -C`).
//!
//! Output of the programs in the panes comes as `%output` lines, in between notifications and the
//! replies to commands. All of it is bytes: neither output nor a captured screen is always valid
//! UTF-8.

use std::str;

/// More than tmux ever sends in one line or one reply.
///
/// The longest is the scrollback: 5000 rows on a wide iPad, with a color for every character.
const LIMIT: usize = 1 << 25;

/// What a line of a reply counts for on top of its length. Whoever takes the reply apart needs
/// memory for each line, however short it is.
const LINE_COST: usize = 64;

/// Something that tmux said. It borrows from the parser, or from what the parser is reading.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Message<'parser> {
    /// What the program in a pane wrote.
    Output {
        pane: &'parser [u8],
        bytes: &'parser [u8],
    },
    /// The answer to one command.
    Reply {
        /// False for the commands that tmux was started with, rather than one that came later.
        is_requested: bool,
        succeeded: bool,
        /// What the command printed. Every line ends with a newline.
        lines: &'parser [u8],
    },
    /// tmux holds back the pane's output, because it wasn't read for too long.
    Paused { pane: &'parser [u8] },
    /// The client has its session now.
    Attached,
    /// A format that the client subscribed to has a new value.
    Value {
        name: &'parser [u8],
        value: &'parser [u8],
    },
    /// tmux ended the conversation. The reason is empty if it gave none.
    Exit { reason: &'parser [u8] },
    /// A line that isn't part of the protocol, such as why tmux can't start.
    Text(&'parser [u8]),
}

/// A reply whose end hasn't come yet.
#[derive(Debug)]
struct Block {
    /// The time, number and flags after `%begin`, which the end of the block repeats.
    arguments: Vec<u8>,
    lines: Vec<u8>,
    line_count: usize,
}

/// Finds the messages in a stream of bytes, which may arrive split anywhere.
#[derive(Debug, Default)]
pub struct Parser {
    /// What was read, from the line on that the last message came from.
    input: Vec<u8>,
    /// Where the next line starts in `input`.
    start: usize,
    /// Where to go on looking for the end of that line.
    searched: usize,
    block: Option<Block>,
    /// What the last message lends, if it isn't in `input` as it is.
    lent: Vec<u8>,
}

impl Parser {
    /// Adds bytes to read. [`Parser::next_message`] says what is in them.
    pub fn feed(&mut self, bytes: &[u8]) {
        self.input.drain(..self.start);
        self.searched -= self.start;
        self.start = 0;
        self.input.extend_from_slice(bytes);
    }

    /// The next message, or `None` if the rest of it hasn't arrived yet.
    #[must_use]
    pub fn next_message(&mut self) -> Option<Message<'_>> {
        loop {
            let unsearched = &self.input[self.searched..];
            let Some(length) = unsearched.iter().position(|&byte| byte == b'\n') else {
                self.searched = self.input.len();
                return None;
            };
            let end = self.searched + length;
            let line = &self.input[self.start..end];
            self.start = end + 1;
            self.searched = self.start;

            let (name, arguments) = split_word(line);
            // Whatever a command prints may look like the end of a block, but not with these
            // arguments.
            let is_end = matches!(name, b"%end" | b"%error");
            if let Some(block) = self
                .block
                .take_if(|block| is_end && block.arguments == arguments)
            {
                self.lent = block.lines;
                return Some(Message::Reply {
                    is_requested: is_requested(arguments),
                    succeeded: name == b"%end",
                    lines: &self.lent,
                });
            }
            if let Some(block) = &mut self.block {
                block.lines.extend_from_slice(line);
                block.lines.push(b'\n');
                block.line_count += 1;
                continue;
            }
            match line.first() {
                None => continue,
                Some(b'%') => {}
                Some(_) => return Some(Message::Text(line)),
            }
            match name {
                b"%output" => {
                    let (pane, data) = split_word(arguments);
                    unescape(data, &mut self.lent);
                    return Some(Message::Output {
                        pane,
                        bytes: &self.lent,
                    });
                }
                b"%extended-output" => {
                    // The pane, how late it is, and maybe more words in later versions.
                    let Some((words, data)) = split_value(arguments) else {
                        continue;
                    };
                    unescape(data, &mut self.lent);
                    return Some(Message::Output {
                        pane: split_word(words).0,
                        bytes: &self.lent,
                    });
                }
                b"%begin" => {
                    self.block = Some(Block {
                        arguments: arguments.to_vec(),
                        lines: Vec::new(),
                        line_count: 0,
                    });
                }
                b"%session-changed" => return Some(Message::Attached),
                b"%pause" => {
                    return Some(Message::Paused {
                        pane: split_word(arguments).0,
                    });
                }
                b"%subscription-changed" => {
                    // The name and some IDs.
                    let Some((words, value)) = split_value(arguments) else {
                        continue;
                    };
                    return Some(Message::Value {
                        name: split_word(words).0,
                        value,
                    });
                }
                b"%exit" => return Some(Message::Exit { reason: arguments }),
                // Nobody here needs the other notifications.
                _ => {}
            }
        }
    }

    /// Whether a line or a reply has gone on for much longer than anything that tmux sends.
    ///
    /// Ask once there are no more messages. Until then the unread ones count as well.
    #[must_use]
    pub fn is_overflowing(&self) -> bool {
        let reply = self
            .block
            .as_ref()
            .map_or(0, |block| block.lines.len() + block.line_count * LINE_COST);
        self.input.len() - self.start + reply > LIMIT
    }
}

/// Undoes tmux's escapes: control characters and backslashes come as three octal digits.
///
/// Whatever was in `bytes` before is gone. Anything that isn't such an escape stays as it is.
pub fn unescape(mut data: &[u8], bytes: &mut Vec<u8>) {
    bytes.clear();
    bytes.reserve(data.len());
    while let Some(length) = data.iter().position(|&byte| byte == b'\\') {
        let (plain, escape) = data.split_at(length);
        bytes.extend_from_slice(plain);
        if let [_, a, b, c, rest @ ..] = escape
            && let Some(byte) = octal([*a, *b, *c])
        {
            bytes.push(byte);
            data = rest;
        } else {
            bytes.push(b'\\');
            data = &escape[1..];
        }
    }
    bytes.extend_from_slice(data);
}

/// The byte that three octal digits stand for.
fn octal(digits: [u8; 3]) -> Option<u8> {
    let mut value = 0;
    for digit in digits {
        if !matches!(digit, b'0'..=b'7') {
            return None;
        }
        value = value * 8 + u16::from(digit - b'0');
    }
    u8::try_from(value).ok()
}

/// Whether a client sent the command, going by the flags at the end of the block's arguments.
fn is_requested(arguments: &[u8]) -> bool {
    let flags = arguments.rsplit(|&byte| byte == b' ').next();
    let flags: Option<u32> = flags.and_then(|flags| str::from_utf8(flags).ok()?.parse().ok());
    flags.is_some_and(|flags| flags & 1 != 0)
}

/// The first word, and what comes after the space behind it.
fn split_word(line: &[u8]) -> (&[u8], &[u8]) {
    match line.iter().position(|&byte| byte == b' ') {
        Some(space) => (&line[..space], &line[space + 1..]),
        None => (line, &[]),
    }
}

/// What comes before and after the first " : ".
fn split_value(arguments: &[u8]) -> Option<(&[u8], &[u8])> {
    const SEPARATOR: &[u8] = b" : ";
    let start = arguments
        .windows(SEPARATOR.len())
        .position(|bytes| bytes == SEPARATOR)?;
    Some((&arguments[..start], &arguments[start + SEPARATOR.len()..]))
}

#[cfg(test)]
mod tests {
    use super::*;

    const TRANSCRIPT: &[u8] = b"\
%begin 1766900000 270 0
%end 1766900000 270 0
%window-add @0
%output %0 a\\134b\\033[1mc\\015\\012 d
%begin 1766900001 281 1
first line

%end of something else
%end 1766900000 280 1
%output %9 not output
%end 1766900001 281 1
%begin 1766900002 282 1
can't find pane: %5
%error 1766900002 282 1
%begin 1766900003 283 1

%end 1766900003 283 1
%extended-output %0 1500 : late : text
%extended-output %0 1500 without a colon
%subscription-changed program $0 @0 0 %0 : vim : x
%subscription-changed program $0 @0 0 %0 : \n\
%pause %0
%continue %0
%session-changed $1 tern-1
%exit
%exit server exited

lost server
 100% of it
";

    fn output<'a>(pane: &'a str, bytes: &'a [u8]) -> Message<'a> {
        Message::Output {
            pane: pane.as_bytes(),
            bytes,
        }
    }

    fn reply(is_requested: bool, succeeded: bool, lines: &str) -> Message<'_> {
        Message::Reply {
            is_requested,
            succeeded,
            lines: lines.as_bytes(),
        }
    }

    /// Feeds the bytes in pieces of this size, and passes on every message.
    fn read(bytes: &[u8], size: usize, mut check: impl FnMut(Message<'_>)) {
        let mut parser = Parser::default();
        for piece in bytes.chunks(size) {
            parser.feed(piece);
            while let Some(message) = parser.next_message() {
                check(message);
            }
        }
    }

    /// The network may split the bytes anywhere.
    #[test]
    fn reads_pieces_of_any_size() {
        let expected = [
            reply(/* is_requested */ false, /* succeeded */ true, ""),
            output("%0", b"a\\b\x1b[1mc\r\n d"),
            reply(
                /* is_requested */ true,
                /* succeeded */ true,
                "first line\n\n%end of something else\n%end 1766900000 280 1\n\
                 %output %9 not output\n",
            ),
            reply(
                /* is_requested */ true,
                /* succeeded */ false,
                "can't find pane: %5\n",
            ),
            reply(
                /* is_requested */ true, /* succeeded */ true, "\n",
            ),
            output("%0", b"late : text"),
            Message::Value {
                name: b"program",
                value: b"vim : x",
            },
            Message::Value {
                name: b"program",
                value: b"",
            },
            Message::Paused { pane: b"%0" },
            Message::Attached,
            Message::Exit { reason: b"" },
            Message::Exit {
                reason: b"server exited",
            },
            Message::Text(b"lost server"),
            Message::Text(b" 100% of it"),
        ];
        for size in [1, 2, 3, 7, 64, TRANSCRIPT.len()] {
            let mut expected = expected.iter();
            read(TRANSCRIPT, size, |message| {
                assert_eq!(Some(&message), expected.next(), "in pieces of {size}");
            });
            assert_eq!(expected.next(), None, "in pieces of {size}");
        }
    }

    #[test]
    fn keeps_bytes_that_are_not_text() {
        let mut messages = 0;
        read(b"%output %3 \xe2\x9d\xff\x80\n", 100, |message| {
            assert_eq!(message, output("%3", b"\xe2\x9d\xff\x80"));
            messages += 1;
        });
        read(b"%begin 1 1 1\n\xff\n%end 1 1 1\n", 100, |message| {
            let lines = b"\xff\n";
            assert!(matches!(message, Message::Reply { lines: l, .. } if l == lines));
            messages += 1;
        });
        assert_eq!(messages, 2);
    }

    /// Whatever a server sends, the parser only ever finds nothing in it.
    #[test]
    fn survives_lines_that_are_cut_short() {
        let mut parser = Parser::default();
        for line in TRANSCRIPT.split_inclusive(|&byte| byte == b'\n') {
            for length in 0..line.len() {
                parser.feed(&line[..length]);
                parser.feed(b"\n");
                while parser.next_message().is_some() {}
                // Ends the block that it may have begun.
                parser = Parser::default();
            }
        }
        parser.feed(b"%\n%output\n%begin\n%end\n%end \n");
        assert_eq!(parser.next_message(), Some(output("", b"")));
        let empty = reply(/* is_requested */ false, /* succeeded */ true, "");
        assert_eq!(parser.next_message(), Some(empty));
        assert_eq!(parser.next_message(), None);
    }

    /// Otherwise a server could fill up the phone's memory.
    #[test]
    #[cfg_attr(miri, ignore = "takes minutes")]
    fn notices_that_a_line_or_a_reply_never_ends() {
        const PIECE: usize = 1 << 20;
        for (start, end) in [("%output %0 ", ""), ("%begin 1 1 1\n", "\n")] {
            let mut parser = Parser::default();
            parser.feed(start.as_bytes());
            let piece = ["x".repeat(PIECE).as_str(), end].concat();
            for _ in 0..LIMIT / PIECE {
                assert!(!parser.is_overflowing());
                parser.feed(piece.as_bytes());
                assert_eq!(parser.next_message(), None);
            }
            assert!(parser.is_overflowing(), "after {start:?}");
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "takes minutes")]
    fn counts_the_lines_of_a_reply() {
        let mut parser = Parser::default();
        parser.feed(b"%begin 1 1 1\n");
        for (count, is_too_much) in [(400_000, false), (200_000, true)] {
            parser.feed("\n".repeat(count).as_bytes());
            assert_eq!(parser.next_message(), None);
            assert_eq!(parser.is_overflowing(), is_too_much);
        }
    }

    /// Outside of a reply, any number of lines is fine.
    #[test]
    #[cfg_attr(miri, ignore = "takes minutes")]
    fn forgets_what_it_has_read() {
        let mut parser = Parser::default();
        let line = [b"%output %0 ", "x".repeat(1 << 16).as_bytes(), b"\n"].concat();
        for _ in 0..1 << 9 {
            parser.feed(&line);
            assert!(parser.next_message().is_some());
            assert!(!parser.is_overflowing());
        }
        assert!(parser.input.capacity() < 1 << 20);
    }

    #[test]
    fn undoes_escapes() {
        let mut bytes = b"from before".to_vec();
        for (escaped, expected) in [
            (r"\000\177\377", &b"\x00\x7f\xff"[..]),
            (r"\134033", br"\033"),
            (r"a\\012b", b"a\\\nb"),
            // Not an escape, so it stays as it is.
            (r"\", br"\"),
            (r"\01", br"\01"),
            (r"\018", br"\018"),
            (r"\777", br"\777"),
            ("", b""),
        ] {
            unescape(escaped.as_bytes(), &mut bytes);
            assert_eq!(bytes, expected, "from {escaped:?}");
        }
    }
}
