//! What Tern and tmux say to each other about one session, apart from sending it.

use std::collections::VecDeque;
use std::mem;

use crate::{error, remote};

use super::command::{MARKER, SIGN_OF_LIFE};
use super::control::{self, Message, Parser};
use super::screen::{self, Screen, State};
use super::server::Size;
use super::shell::Event;

/// How many seconds of output tmux holds for a connection that doesn't take it.
///
/// After that it drops them, and Tern asks for the screen instead, which has all that still fits on
/// the terminal. More would only take memory on the server, and delay what Ctrl-C does.
const PATIENCE: u32 = 3;

/// The subscription to which program has the terminal.
const PROGRAM: &str = "program";

/// The subscription to whether the terminal shows the alternate screen.
const ALTERNATE: &str = "alternate";

/// Nobody's startup files say this much.
const LONGEST_PREAMBLE: usize = 1 << 20;
/// How many answers in a row may be cut short before Tern does without.
///
/// On a very busy server most of them are, and without an answer a session doesn't start, or shows
/// the wrong screen. So this is only here to end what would never end by itself.
const MOST_CUT_ANSWERS: usize = 50;

/// What Tern waits for an answer to.
///
/// The commands on one line are run together, with no output in between. If one fails, the rest
/// aren't run.
#[derive(Debug)]
struct Request {
    purpose: Purpose,
    command_count: usize,
    /// The terminal's size when it was sent.
    size: Size,
    replies: Vec<Reply>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Purpose {
    SetUp,
    MainScreen,
    AlternateScreen,
    CursorRow,
    SignOfLife,
    Other,
}

#[derive(Debug)]
struct Reply {
    succeeded: bool,
    /// What the command printed. Every line ends with a newline.
    text: Vec<u8>,
}

impl Reply {
    fn lines(&self) -> Vec<&[u8]> {
        let lines = self.text.split_inclusive(|&byte| byte == b'\n');
        lines
            .map(|line| line.strip_suffix(b"\n").unwrap_or(line))
            .collect()
    }

    fn first_line(&self) -> &[u8] {
        self.lines().first().copied().unwrap_or_default()
    }

    /// All of the text, as one line. Up to tmux 3.6 the name of a program can have a break in it.
    fn single_line(&self) -> &[u8] {
        self.text.strip_suffix(b"\n").unwrap_or(&self.text)
    }

    fn state(&self) -> Option<State> {
        State::parse(self.single_line())
    }

    /// Whether the server was too busy to say all of the state, so that it's worth asking again.
    fn is_cut_short(&self) -> bool {
        self.succeeded && screen::is_cut_short(self.single_line())
    }
}

/// Follows one client of tmux, from its start to its end.
///
/// What it wants to tell tmux piles up until [`Conversation::take_commands`].
#[derive(Debug)]
pub struct Conversation {
    session: String,
    /// Whether the session was still there, as soon as that's known.
    is_returning: Option<bool>,
    /// Why tmux gave up, if it did.
    failure: Option<String>,
    /// The last that tmux said outside of the protocol before the session was there.
    complaint: String,

    parser: Parser,
    requests: VecDeque<Request>,
    events: VecDeque<Event>,
    commands: String,
    /// The start of what came before the marker.
    preamble: Vec<u8>,
    pane: Option<String>,
    size: Size,
    /// How much scrollback comes back, which is all that the terminal keeps.
    history_lines: u32,
    /// Whether the screen is on its way.
    ///
    /// Until it's there, output is left out if the terminal missed something before it. The screen
    /// includes it.
    is_restoring: bool,
    /// Whether the last event was a screen, which the terminal may not have shown yet.
    is_showing_screen: bool,
    /// Whether the next output is the first since a screen, and may start inside a character.
    follows_screen: bool,
    /// Whether the terminal has shown everything that the pane had to show.
    is_up_to_date: bool,
    /// Whether the main screen behind a full-screen program is only a guess.
    ///
    /// tmux gives the main screen its size, and Tern the right text for it, once the program ends.
    has_stale_main_screen: bool,
    /// Whether there are more rows since the terminal was last compared with tmux.
    has_unchecked_rows: bool,
    /// How many of the last answers were cut short.
    cut_answer_count: usize,
    has_set_up: bool,
    has_ended: bool,

    seconds_between_signs: u64,
    seconds: u64,
    sign_count: u64,
    /// Whether the last sign of life didn't arrive.
    has_missed_sign: bool,
    /// Whether anything came in since the last second passed.
    has_news: bool,
    /// Whether anything came in since the last nudge.
    has_news_since_nudge: bool,
    /// Whether the program wrote something since the last nudge.
    has_output_since_nudge: bool,
}

impl Conversation {
    #[must_use]
    pub fn new(session: &str, size: Size, history_lines: u32, seconds_between_signs: u64) -> Self {
        Self {
            session: session.to_owned(),
            is_returning: None,
            failure: None,
            complaint: String::new(),
            parser: Parser::default(),
            requests: VecDeque::new(),
            events: VecDeque::new(),
            commands: String::new(),
            preamble: Vec::new(),
            pane: None,
            size,
            history_lines,
            is_restoring: false,
            is_showing_screen: false,
            follows_screen: false,
            is_up_to_date: true,
            has_stale_main_screen: false,
            has_unchecked_rows: false,
            cut_answer_count: 0,
            has_set_up: false,
            has_ended: false,
            seconds_between_signs: seconds_between_signs.max(1),
            seconds: 0,
            sign_count: 0,
            has_missed_sign: false,
            has_news: false,
            has_news_since_nudge: true,
            has_output_since_nudge: false,
        }
    }

    /// The session is there, and typing reaches it.
    #[must_use]
    pub fn is_ready(&self) -> bool {
        self.pane.is_some()
    }

    /// Whether the session was still there. False as long as that isn't known.
    #[must_use]
    pub fn is_returning(&self) -> bool {
        self.is_returning.unwrap_or(false)
    }

    /// tmux gave up before the session was there.
    #[must_use]
    pub fn has_failed(&self) -> bool {
        self.failure.is_some()
    }

    /// Why there's no session, on one line for the user, or empty if tmux didn't say.
    #[must_use]
    pub fn failure_reason(&self) -> String {
        let reasons = [self.failure.as_deref(), Some(self.complaint.as_str())];
        let reason = reasons
            .into_iter()
            .flatten()
            .find(|reason| !reason.is_empty());
        error::printable(reason.unwrap_or_default())
    }

    /// The next event for the terminal, which is done with the one before by the time it asks.
    #[must_use]
    pub fn next_event(&mut self) -> Option<Event> {
        let event = self.events.pop_front();
        self.is_showing_screen = matches!(event, Some(Event::Screen { .. }));
        event
    }

    /// What to send to tmux, which may be nothing.
    #[must_use]
    pub fn take_commands(&mut self) -> String {
        mem::take(&mut self.commands)
    }

    // MARK: From tmux

    /// Reads what tmux wrote, which may be split anywhere.
    pub fn receive(&mut self, bytes: &[u8]) {
        self.has_news = true;
        let preamble;
        let mut bytes = bytes;
        if self.is_returning.is_none() {
            self.preamble.extend_from_slice(bytes);
            let Some(marker) = find_marker(&self.preamble) else {
                if self.preamble.len() > LONGEST_PREAMBLE {
                    // Keeps the end, where the marker may have begun.
                    self.preamble.drain(..self.preamble.len() - 1024);
                }
                return;
            };
            self.is_returning = Some(marker.is_returning);
            preamble = mem::take(&mut self.preamble);
            bytes = &preamble[marker.end..];
            // An old session waits for its screen, and what comes before is part of that.
            self.is_restoring = marker.is_returning;
            self.is_up_to_date = !marker.is_returning;
        }
        // The messages borrow from it.
        let mut parser = mem::take(&mut self.parser);
        parser.feed(bytes);
        while !self.has_ended
            && let Some(message) = parser.next_message()
        {
            self.handle(message);
        }
        if self.has_ended {
            return;
        }
        if parser.is_overflowing() {
            // Before the phone runs out of memory.
            self.end("The server sent something that tmux wouldn't");
        } else {
            self.parser = parser;
        }
    }

    fn handle(&mut self, message: Message<'_>) {
        match message {
            Message::Output { pane, bytes } => self.show(pane, bytes),
            Message::Reply {
                is_requested: true,
                succeeded,
                lines,
            } => self.receive_reply(Reply {
                succeeded,
                text: lines.to_vec(),
            }),
            // The commands that tmux was started with. Without them there's no session.
            Message::Reply {
                succeeded, lines, ..
            } => {
                if !succeeded {
                    self.fail(lines);
                }
            }
            Message::Attached => {
                // tmux may read commands before it has a session, and then they'd fail.
                if !self.has_set_up {
                    self.set_up();
                }
            }
            Message::Paused { pane } => {
                if self.is_mine(pane) {
                    self.is_up_to_date = false;
                    // The screen that is on its way comes from after this.
                    if !self.is_restoring {
                        self.request_screen(Purpose::MainScreen);
                    }
                }
            }
            Message::Value { name, value } => {
                if name == PROGRAM.as_bytes() {
                    self.events.push_back(Event::Program(program_name(value)));
                } else if name == ALTERNATE.as_bytes()
                    && value == b"0"
                    && self.has_stale_main_screen
                    && !self.is_restoring
                {
                    self.request_screen(Purpose::MainScreen);
                }
            }
            Message::Text(line) => {
                if !self.is_ready() {
                    self.complaint = String::from_utf8_lossy(line).into_owned();
                }
            }
            Message::Exit { reason } => self.end(&String::from_utf8_lossy(reason)),
        }
    }

    fn is_mine(&self, pane: &[u8]) -> bool {
        self.pane
            .as_ref()
            .is_some_and(|mine| mine.as_bytes() == pane)
    }

    /// Passes on what the program wrote.
    fn show(&mut self, pane: &[u8], mut bytes: &[u8]) {
        self.has_output_since_nudge = true;
        // While a redraw is on its way, the terminal still has to hear of modes that change.
        if self.is_restoring && !self.is_up_to_date || self.is_ready() && !self.is_mine(pane) {
            return;
        }
        if self.follows_screen {
            // tmux doesn't say which character it's in the middle of, so that one is lost.
            let is_inside = |byte: &u8| matches!(byte, 0x80..=0xbf);
            let start = bytes.iter().position(|byte| !is_inside(byte));
            bytes = &bytes[start.unwrap_or(bytes.len())..];
            self.follows_screen = bytes.is_empty();
        }
        if bytes.is_empty() {
            return;
        }
        // Many small pieces make one event.
        if let Some(Event::Output(before)) = self.events.back_mut() {
            before.extend_from_slice(bytes);
        } else {
            self.events.push_back(Event::Output(bytes.to_vec()));
        }
    }

    /// Notes why there is no session. The first reason stays.
    fn fail(&mut self, reason: &[u8]) {
        self.failure
            .get_or_insert_with(|| String::from_utf8_lossy(reason).into_owned());
    }

    fn end(&mut self, reason: &str) {
        self.has_ended = true;
        if !self.is_ready() {
            self.fail(reason.as_bytes());
        }
        self.events.push_back(Event::Closed {
            exit_status: None,
            connection_lost: false,
        });
    }

    fn receive_reply(&mut self, reply: Reply) {
        let Some(request) = self.requests.front_mut() else {
            return;
        };
        let is_last = !reply.succeeded || request.replies.len() + 1 == request.command_count;
        request.replies.push(reply);
        if is_last && let Some(request) = self.requests.pop_front() {
            self.finish(&request);
        }
    }

    /// Takes the answer to a request. It's cut short if one of the commands failed.
    fn finish(&mut self, request: &Request) {
        let Some(last) = request.replies.last() else {
            return;
        };
        match request.purpose {
            Purpose::SetUp => match last.state() {
                Some(state) if last.succeeded => {
                    self.cut_answer_count = 0;
                    self.pane = Some(state.pane);
                    self.subscribe();
                    if self.is_returning() {
                        self.request_screen(Purpose::MainScreen);
                    }
                }
                _ if last.is_cut_short() && self.may_ask_again() => self.set_up(),
                _ => self.fail(&last.text),
            },
            Purpose::MainScreen | Purpose::AlternateScreen => self.receive_screen(request),
            Purpose::CursorRow => {
                if !last.succeeded {
                    return;
                }
                let is_current = request.size == self.size && !self.is_restoring;
                let line = String::from_utf8_lossy(last.first_line());
                let answer = line.split_once(' ');
                let Some((is_alternate, Ok(row))) =
                    answer.map(|(is_alternate, row)| (is_alternate, row.parse::<u32>()))
                else {
                    // The server was too busy to say.
                    if is_current && self.may_ask_again() {
                        self.request_cursor_row();
                    }
                    return;
                };
                self.cut_answer_count = 0;
                // That's the cursor of the full-screen program, which says nothing about the main
                // screen.
                if is_alternate == "1" {
                    self.has_stale_main_screen = true;
                }
                if is_current {
                    self.has_unchecked_rows = false;
                    self.events.push_back(Event::CursorRow(row));
                }
            }
            Purpose::SignOfLife => self.has_missed_sign = !last.succeeded,
            Purpose::Other => {}
        }
    }

    /// Counts an answer that was cut short, and returns whether another try is all right.
    fn may_ask_again(&mut self) -> bool {
        self.cut_answer_count += 1;
        self.cut_answer_count < MOST_CUT_ANSWERS
    }

    // MARK: The screen

    /// Asks for the screen as it is now.
    ///
    /// What it takes depends on which screen is showing, and only the answer says that.
    ///
    /// A busy server can also cut short the numbers for `-S` and `-E`, and doesn't say so. Then the
    /// scrollback is missing, or has the program's rows in it as well, until the next screen.
    fn request_screen(&mut self, purpose: Purpose) {
        let Some(pane) = &self.pane else {
            return;
        };
        let capture = format!("capture-pane -p -e -t {pane}");
        let history = format!("{capture} -J -S -{}", self.history_lines);
        let mut commands = vec![
            resize_window(pane, self.size),
            // From here on output comes again, if it was paused.
            format!("refresh-client -A '{pane}:continue'"),
            format!("display-message -p -t {pane} '{}'", screen::FORMAT),
            format!("capture-pane -p -P -C -t {pane}"),
        ];
        commands.extend(if purpose == Purpose::AlternateScreen {
            vec![
                format!("{history} -E -1"),
                format!("{capture} -N -a -q"),
                format!("{capture} -N"),
            ]
        } else {
            vec![history, format!("{capture} -N")]
        });
        self.is_restoring = true;
        self.request(purpose, &commands);
    }

    fn receive_screen(&mut self, request: &Request) {
        let replies = &request.replies;
        let is_complete =
            replies.len() == request.command_count && replies.iter().all(|reply| reply.succeeded);
        let answer = replies.get(2).filter(|_| is_complete);
        let Some(state) = answer.and_then(Reply::state) else {
            if answer.is_some_and(Reply::is_cut_short) && self.may_ask_again() {
                self.request_screen(request.purpose);
            } else {
                // Most likely the pane is gone, and tmux is about to say so.
                self.is_restoring = false;
            }
            return;
        };
        self.cut_answer_count = 0;
        let purpose = if state.is_alternate {
            Purpose::AlternateScreen
        } else {
            Purpose::MainScreen
        };
        // If it hasn't got the size that was asked for, somebody split the window in another
        // client.
        let has_the_size = request.size == self.size || state.size == self.size;
        if !has_the_size || request.purpose != purpose {
            self.request_screen(purpose);
            return;
        }
        let (pending, screen) = match replies.as_slice() {
            [_, _, _, pending, history, saved, visible] if state.is_alternate => {
                // Without any history, a capture up to the last line of it returns the first row
                // instead.
                let mut lines = if state.history_size > 0 {
                    history.lines()
                } else {
                    Vec::new()
                };
                let saved = saved.lines();
                lines.extend_from_slice(&saved);
                let screen = Screen {
                    state,
                    lines,
                    saved_row_count: saved.len(),
                    visible_rows: visible.lines(),
                };
                (pending, screen)
            }
            [_, _, _, pending, lines, visible] if !state.is_alternate => {
                let screen = Screen {
                    state,
                    lines: lines.lines(),
                    saved_row_count: 0,
                    visible_rows: visible.lines(),
                };
                (pending, screen)
            }
            // Not the replies to these commands, so there's no screen to wait for.
            _ => {
                self.is_restoring = false;
                return;
            }
        };
        let mut unfinished = Vec::new();
        control::unescape(pending.first_line(), &mut unfinished);
        let is_redraw = self.is_up_to_date;
        self.events.push_back(Event::Screen {
            output: screen.render(is_redraw),
            unfinished,
            is_redraw,
        });
        self.is_restoring = false;
        self.is_up_to_date = true;
        self.has_unchecked_rows = false;
        self.follows_screen = true;
        self.has_stale_main_screen = purpose == Purpose::AlternateScreen;
    }

    // MARK: To tmux

    fn set_up(&mut self) {
        self.has_set_up = true;
        let target = remote::quote(&format!("={}:", self.session));
        self.request(
            Purpose::SetUp,
            &[
                format!("refresh-client -f pause-after={PATIENCE}"),
                format!("display-message -p -t {target} '{}'", screen::FORMAT),
            ],
        );
    }

    /// Asks tmux to say when one of the values changes.
    ///
    /// They're the pane's, even if there's only one. Up to tmux 3.6 the server crashes, with all
    /// sessions, if a session ends while a client that's behind has asked for a value of the
    /// session.
    ///
    /// If a busy server cuts one short, it's empty for a second. For the program that means the
    /// shell, and for the alternate screen nothing.
    fn subscribe(&mut self) {
        let Some(pane) = &self.pane else {
            return;
        };
        // Empty while the shell itself has the terminal.
        let program =
            "#{?#{==:#{pane_current_command},#{b:default-shell}},,#{pane_current_command}}";
        let commands = [
            format!("refresh-client -B '{PROGRAM}:{pane}:{program}'"),
            format!("refresh-client -B '{ALTERNATE}:{pane}:#{{alternate_on}}'"),
        ];
        self.request(Purpose::Other, &commands);
    }

    /// Tells tmux about the terminal's new size.
    ///
    /// SwiftTerm and tmux wrap long lines differently when the width changes, and a screen on its
    /// way is for the old size, so either takes a new screen. When there are more rows, they may
    /// fill them differently, and the cursor shows if they did.
    pub fn resize(&mut self, size: Size) {
        let old = self.size;
        if size.columns == 0 || size.rows == 0 || size == old {
            return;
        }
        let has_pending_screen = self.is_showing_screen
            || self
                .events
                .iter()
                .any(|event| matches!(event, Event::Screen { .. }));
        self.has_unchecked_rows |= size.rows > old.rows;
        self.size = size;
        // The screen that was asked for has the wrong size now, so it's asked for again.
        if self.is_restoring || self.has_ended {
            return;
        }
        let Some(pane) = &self.pane else {
            return;
        };
        if size.columns != old.columns || has_pending_screen {
            self.request_screen(Purpose::MainScreen);
        } else if self.has_unchecked_rows {
            self.request_cursor_row();
        } else {
            let resize = resize_window(pane, size);
            self.request(Purpose::Other, &[resize]);
        }
    }

    /// Asks where the cursor is once the pane has the terminal's size.
    ///
    /// The row comes last, so that it's only there if the answer is complete.
    fn request_cursor_row(&mut self) {
        let Some(pane) = &self.pane else {
            return;
        };
        let commands = [
            resize_window(pane, self.size),
            format!("display-message -p -t {pane} '#{{alternate_on}} #{{cursor_y}}'"),
        ];
        self.request(Purpose::CursorRow, &commands);
    }

    /// Asks for the whole screen, for a terminal that shows it differently than tmux.
    pub fn redraw(&mut self) {
        if !self.is_restoring && !self.has_ended {
            self.request_screen(Purpose::MainScreen);
        }
    }

    /// Keeps the conversation going, once a second.
    ///
    /// When tmux drops output that wasn't read, it can forget to send what waited behind it, until
    /// the next command. That may be replies, or that it dropped something. So if nothing comes in
    /// any more, while replies are missing or after output, it gets a command.
    pub fn second_passed(&mut self) {
        self.seconds += 1;
        self.has_news_since_nudge |= self.has_news;
        let may_be_stuck =
            self.has_output_since_nudge || self.has_news_since_nudge && !self.requests.is_empty();
        let needs_nudge = !self.has_news && may_be_stuck;
        self.has_news = false;
        if needs_nudge {
            self.has_news_since_nudge = false;
            self.has_output_since_nudge = false;
        }
        let is_time = self.seconds.is_multiple_of(self.seconds_between_signs);
        if needs_nudge || is_time || self.has_missed_sign {
            self.show_sign_of_life();
        }
    }

    /// Tells the loop next to tmux's client that Tern is still there.
    fn show_sign_of_life(&mut self) {
        if let Some(pane) = &self.pane
            && !self.has_ended
        {
            self.sign_count += 1;
            self.has_missed_sign = false;
            let sign = format!("set-option -t {pane} {SIGN_OF_LIFE} {}", self.sign_count);
            self.request(Purpose::SignOfLife, &[sign]);
        }
    }

    /// Types something.
    pub fn send_keys(&mut self, bytes: &[u8]) {
        use std::fmt::Write;

        let Some(pane) = self.pane.as_ref().filter(|_| !self.has_ended) else {
            return;
        };
        let start = format!("send-keys -t {pane} -H");
        for bytes in bytes.chunks(256) {
            // In hexadecimal, so that nothing in it means something to tmux.
            let mut command = start.clone();
            for byte in bytes {
                let _ = write!(command, " {byte:x}");
            }
            self.request(Purpose::Other, &[command]);
        }
    }

    fn request(&mut self, purpose: Purpose, commands: &[String]) {
        self.requests.push_back(Request {
            purpose,
            command_count: commands.len(),
            size: self.size,
            replies: Vec::new(),
        });
        self.commands += &commands.join(" ; ");
        self.commands.push('\n');
    }
}

fn resize_window(pane: &str, size: Size) -> String {
    let Size { columns, rows } = size;
    format!("resize-window -t {pane} -x {columns} -y {rows}")
}

/// The line with the marker.
#[derive(Debug)]
struct Marker {
    /// Whether the session was still there.
    is_returning: bool,
    /// Where the line ends.
    end: usize,
}

/// Finds the line with the marker.
fn find_marker(bytes: &[u8]) -> Option<Marker> {
    let mut end = 0;
    for line in bytes.split_inclusive(|&byte| byte == b'\n') {
        end += line.len();
        let words = str::from_utf8(line)
            .ok()
            .filter(|line| line.ends_with('\n'));
        let is_returning = match words.and_then(|line| line.trim_ascii().split_once(' ')) {
            Some((MARKER, "attached")) => true,
            Some((MARKER, "created")) => false,
            _ => continue,
        };
        return Some(Marker { is_returning, end });
    }
    None
}

/// The name to show for what tmux calls the current command.
fn program_name(command: &[u8]) -> Option<String> {
    let command = error::printable(&String::from_utf8_lossy(command));
    let name = command.rsplit('/').find(|name| !name.is_empty())?;
    // On Rocky and its kin, cat, tail and many more are one program with this name.
    (name != "coreutils").then(|| name.to_owned())
}

#[cfg(test)]
mod tests {
    use std::iter;

    use super::*;

    const SIZE: Size = Size {
        columns: 20,
        rows: 3,
    };

    /// A conversation, and the tmux that takes part in it.
    struct Test {
        conversation: Conversation,
        reply_count: u32,
    }

    impl Test {
        fn new() -> Self {
            Self {
                conversation: Conversation::new("tern-1", SIZE, 700, 20),
                reply_count: 0,
            }
        }

        /// Starts a session that is ready, and that wasn't there before.
        fn created() -> Self {
            let mut test = Self::new();
            test.start("created");
            assert_eq!(test.set_up(), "");
            test
        }

        /// Starts a session that was there before, up to the request for its screen.
        fn attached() -> Self {
            let mut test = Self::new();
            test.start("attached");
            let request = commands(&test.set_up());
            assert_eq!(request.len(), 6);
            assert_eq!(request[0], "resize-window -t %4 -x 20 -y 3");
            assert_eq!(request[4], "capture-pane -p -e -t %4 -J -S -700");
            test
        }

        /// Receives some text, and returns the commands that follow from it.
        fn receive(&mut self, text: &str) -> String {
            self.conversation.receive(text.as_bytes());
            self.conversation.take_commands()
        }

        /// Answers commands the way tmux does, with these lines for each.
        fn reply(&mut self, replies: &[&[&str]]) -> String {
            let text = self.replies(replies, "%end");
            self.receive(&text)
        }

        /// The last command fails.
        fn fail(&mut self, reason: &str) -> String {
            let text = self.replies(&[&[reason]], "%error");
            self.receive(&text)
        }

        fn replies(&mut self, replies: &[&[&str]], end: &str) -> String {
            let mut text = String::new();
            for lines in replies {
                self.reply_count += 1;
                let number = self.reply_count;
                text += &format!("%begin 1 {number} 1\n");
                for line in *lines {
                    text += line;
                    text.push('\n');
                }
                text += &format!("{end} 1 {number} 1\n");
            }
            text
        }

        fn start(&mut self, start: &str) {
            let marker = format!("Welcome!\n\n{MARKER} {start}\n%begin 1 1 0\n%end 1 1 0\n");
            assert_eq!(
                self.receive(&marker),
                "",
                "too early: there may be no session yet"
            );
            let set_up = self.receive("%session-changed $1 tern-1\n");
            assert_eq!(commands(&set_up).len(), 2);
            assert!(!self.conversation.is_ready());
        }

        /// Answers the first commands, and returns the next ones.
        fn set_up(&mut self) -> String {
            let next = self.reply(&[&[], &[&state(SIZE, /* is_alternate */ false)]]);
            let (subscriptions, rest) = next.split_once('\n').unwrap();
            let subscriptions: Vec<_> = subscriptions.split(" ; ").collect();
            assert_eq!(subscriptions.len(), 2);
            for subscription in subscriptions {
                assert!(subscription.starts_with("refresh-client -B '"));
                assert!(subscription.contains(":%4:"));
            }
            assert_eq!(self.reply(&[&[], &[]]), "");
            assert!(self.conversation.is_ready());
            rest.to_owned()
        }

        fn resize(&mut self, columns: usize, rows: usize) -> Vec<String> {
            self.conversation.resize(Size { columns, rows });
            commands(&self.conversation.take_commands())
        }

        fn second(&mut self) -> Vec<String> {
            self.conversation.second_passed();
            commands(&self.conversation.take_commands())
        }

        fn send_keys(&mut self, bytes: &[u8]) -> String {
            self.conversation.send_keys(bytes);
            self.conversation.take_commands()
        }

        fn events(&mut self) -> Vec<Event> {
            iter::from_fn(|| self.conversation.next_event()).collect()
        }
    }

    /// The commands on one line.
    fn commands(text: &str) -> Vec<String> {
        if text.is_empty() {
            return Vec::new();
        }
        let line = text.strip_suffix('\n').expect("a whole line");
        assert!(!line.contains('\n'), "more than one line: {text}");
        line.split(" ; ").map(str::to_owned).collect()
    }

    fn state(size: Size, is_alternate: bool) -> String {
        let Size { columns, rows } = size;
        let (alternate, bottom) = (u8::from(is_alternate), rows - 1);
        format!(
            "%4|{columns}|{rows}|0|2|1|{alternate}|0|0|1|0|0|0|0|1|\
             0|0|0|0|0|0|{bottom}||zsh|box|title|%4"
        )
    }

    fn output(text: &str) -> Event {
        Event::Output(text.as_bytes().to_vec())
    }

    /// What a screen prints, if that's what the event is.
    fn screen(event: Option<&Event>) -> String {
        match event {
            Some(Event::Screen { output, .. }) => String::from_utf8(output.clone()).unwrap(),
            other => panic!("not a screen: {other:?}"),
        }
    }

    const CLOSED: Event = Event::Closed {
        exit_status: None,
        connection_lost: false,
    };

    #[test]
    fn starts_a_new_session() {
        let mut test = Test::new();
        test.start("created");
        assert!(!test.conversation.is_returning());
        assert_eq!(
            test.receive("%output %4 $ \n"),
            "",
            "the shell may be faster than the answer"
        );
        assert_eq!(test.set_up(), "");
        assert_eq!(test.events(), [output("$ ")]);

        assert_eq!(test.send_keys(b"ls\r"), "send-keys -t %4 -H 6c 73 d\n");
        assert_eq!(
            test.receive("%output %4 a\n%output %5 x\n%output %4 b\n"),
            ""
        );
        assert_eq!(
            test.events(),
            [output("ab")],
            "many small pieces are shown at once, and other panes aren't Tern's"
        );
        assert_eq!(test.receive("%exit\n%output %4 c\n"), "");
        assert_eq!(test.events(), [CLOSED]);
        assert_eq!(test.send_keys(b"x"), "");
    }

    /// The network may split the bytes anywhere.
    #[test]
    fn reads_pieces_of_any_size() {
        let text = format!("Hi\n{MARKER} \n{MARKER} attached\n%session-changed $1 tern-1\n");
        for size in 1..text.len() {
            let mut test = Test::new();
            for piece in text.as_bytes().chunks(size) {
                test.conversation.receive(piece);
            }
            assert!(test.conversation.is_returning());
            assert_eq!(commands(&test.conversation.take_commands()).len(), 2);
        }
    }

    #[test]
    fn a_long_welcome_does_not_hide_the_marker() {
        let mut test = Test::new();
        // Miri is slow.
        let count = if cfg!(miri) { 1 } else { 40 };
        let line = "x".repeat(50_000);
        for _ in 0..count {
            assert_eq!(test.receive(&line), "");
        }
        assert!(test.conversation.preamble.len() <= LONGEST_PREAMBLE);
        test.receive("\n__TERN_");
        test.receive("TMUX__ attached\n");
        assert!(test.conversation.is_returning());
    }

    #[test]
    fn brings_back_the_main_screen() {
        let mut test = Test::attached();
        assert!(test.conversation.is_returning());
        assert_eq!(
            test.receive("%output %4 early\n"),
            "",
            "this is on the screen that's coming"
        );
        let state = state(SIZE, /* is_alternate */ false);
        let mut text = test
            .replies(
                &[
                    &[],
                    &[],
                    &[&state],
                    &["\\033[3"],
                    &["old", "$ "],
                    &["old", "$ ", ""],
                ],
                "%end",
            )
            .into_bytes();
        // Starts with the end of a character whose start came before the screen.
        text.extend_from_slice(b"%output %4 \x94\x80");
        text.extend_from_slice("later ─\n".as_bytes());
        test.conversation.receive(&text);
        assert_eq!(test.conversation.take_commands(), "");
        let events = test.events();
        assert_eq!(events.len(), 2);
        assert!(screen(events.first()).contains("old"));
        let Event::Screen {
            unfinished,
            is_redraw,
            ..
        } = &events[0]
        else {
            unreachable!("it was a screen above")
        };
        assert_eq!(
            unfinished, b"\x1b[3",
            "the rest of this sequence is in what comes later"
        );
        assert!(!is_redraw, "the terminal has seen nothing of this pane yet");
        assert_eq!(events[1], output("later ─"));
    }

    #[test]
    fn brings_back_a_full_screen_program() {
        let mut test = Test::attached();
        // The first request is for a main screen, and the answer says that it isn't one.
        let state = state(SIZE, /* is_alternate */ true);
        let request = test.reply(&[&[], &[], &[&state], &[], &["~"], &["~"]]);
        assert_eq!(commands(&request).len(), 7);
        assert!(test.events().is_empty());
        // There's no history, so what looks like it is a row of the program.
        let next = test.reply(&[
            &[],
            &[],
            &[&state],
            &[],
            &["VIM"],
            &["$ vi", "", ""],
            &["VIM", "~", "~"],
        ]);
        assert_eq!(next, "");
        let events = test.events();
        assert_eq!(events.len(), 1);
        let output = screen(events.first());
        assert!(output.contains("$ vi"));
        assert_eq!(output.matches("VIM").count(), 1);
    }

    fn alternate(is_on: bool) -> String {
        let value = u8::from(is_on);
        format!("%subscription-changed alternate $1 @1 0 %4 : {value}\n")
    }

    /// tmux only gives the main screen its size once the program has ended.
    #[test]
    fn looks_again_when_a_full_screen_program_ends() {
        let mut test = Test::created();
        let on_and_off = alternate(true) + &alternate(false);
        assert_eq!(
            test.receive(&(alternate(false) + &on_and_off)),
            "",
            "as long as the terminal saw everything, it's right as it is"
        );
        let wide = Size {
            columns: 30,
            rows: 3,
        };
        let program = state(wide, /* is_alternate */ true);
        assert_eq!(test.resize(30, 3).len(), 6);
        let request = test.reply(&[&[], &[], &[&program], &[], &["~"], &["~"]]);
        assert_eq!(commands(&request).len(), 7);
        test.reply(&[
            &[],
            &[],
            &[&program],
            &[],
            &["VIM"],
            &["$ vi", "", ""],
            &["VIM", "~", "~"],
        ]);
        assert_eq!(test.events().len(), 1);
        assert_eq!(test.receive(&alternate(true)), "");
        assert_eq!(commands(&test.receive(&alternate(false))).len(), 6);
        let shell = state(wide, /* is_alternate */ false);
        test.reply(&[&[], &[], &[&shell], &[], &["$ vi"], &["$ vi", "", ""]]);
        assert_eq!(test.events().len(), 1);
        assert_eq!(test.receive(&on_and_off), "");
    }

    /// tmux wraps long lines its own way, and a screen for the old size is no use.
    #[test]
    fn asks_for_the_screen_when_the_width_changes() {
        let mut test = Test::created();
        let state = |columns, rows| state(Size { columns, rows }, /* is_alternate */ false);
        assert_eq!(
            test.resize(20, 2),
            ["resize-window -t %4 -x 20 -y 2"],
            "the keyboard only changes the height"
        );
        test.reply(&[&[]]);
        assert!(test.resize(20, 2).is_empty());
        assert!(test.resize(0, 0).is_empty());
        assert_eq!(test.resize(30, 2).len(), 6);
        assert!(
            test.resize(20, 3).is_empty(),
            "turned back before the answer: that one is for the wrong size, so it's asked for again"
        );
        let old = state(30, 2);
        let again = test.reply(&[&[], &[], &[&old], &[], &["a"], &["a", ""]]);
        assert_eq!(commands(&again)[0], "resize-window -t %4 -x 20 -y 3");
        assert!(test.events().is_empty());
        let new = state(20, 3);
        let next = test.reply(&[&[], &[], &[&new], &[], &["b"], &["b", "", ""]]);
        assert_eq!(next, "");

        assert_eq!(
            test.resize(20, 2).len(),
            6,
            "the new screen is on its way to the terminal"
        );
        let shorter = state(20, 2);
        test.reply(&[&[], &[], &[&shorter], &[], &["c"], &["c", ""]]);
        assert!(screen(test.conversation.next_event().as_ref()).contains('b'));
        assert!(screen(test.conversation.next_event().as_ref()).contains('c'));
        assert_eq!(
            test.resize(20, 3).len(),
            6,
            "the new screen was just handed over"
        );
        test.reply(&[&[], &[], &[&new], &[], &["b"], &["b", "", ""]]);
        assert_eq!(test.events().len(), 1);
        assert_eq!(
            test.resize(20, 2).len(),
            1,
            "the terminal has shown it by the time it asks for more"
        );
    }

    /// tmux may fill new rows with scrollback where SwiftTerm leaves them empty.
    #[test]
    fn asks_where_the_cursor_is_when_there_are_more_rows() {
        let mut test = Test::created();
        let question = "display-message -p -t %4 '#{alternate_on} #{cursor_y}'";
        assert_eq!(
            test.resize(20, 5),
            ["resize-window -t %4 -x 20 -y 5", question]
        );
        test.reply(&[&[], &["0 2"]]);
        assert_eq!(test.events(), [Event::CursorRow(2)]);
        // The answer comes too late for this size, so it's asked again.
        test.resize(20, 6);
        assert_eq!(test.resize(20, 4).last().unwrap(), question);
        test.reply(&[&[], &["0 3"]]);
        assert!(test.events().is_empty());
        test.reply(&[&[], &["0 1"]]);
        assert_eq!(test.events(), [Event::CursorRow(1)]);
        assert_eq!(test.resize(20, 3).len(), 1);
        test.reply(&[&[]]);
        test.resize(20, 4);
        test.reply(&[&[], &["0 1"]]);
        assert_eq!(test.events(), [Event::CursorRow(1)]);

        test.conversation.redraw();
        assert_eq!(commands(&test.conversation.take_commands()).len(), 6);
        let state = state(
            Size {
                columns: 20,
                rows: 4,
            },
            /* is_alternate */ false,
        );
        test.reply(&[&[], &[], &[&state], &[], &["a"], &["a", "", "", ""]]);
        let event = test.conversation.next_event();
        assert!(
            matches!(
                event,
                Some(Event::Screen {
                    is_redraw: true,
                    ..
                })
            ),
            "{event:?}"
        );
    }

    /// The cursor is the program's then, and says nothing about the main screen.
    #[test]
    fn looks_at_the_main_screen_once_a_program_ends_after_there_were_more_rows() {
        let mut test = Test::created();
        test.resize(20, 5);
        test.reply(&[&[], &["1 0"]]);
        assert_eq!(test.events(), [Event::CursorRow(0)]);
        assert_eq!(commands(&test.receive(&alternate(false))).len(), 6);
    }

    /// Otherwise the terminal would still have the old modes after the redraw.
    #[test]
    fn shows_what_comes_during_a_redraw() {
        let mut test = Test::created();
        let mode = "%output %4 \\033[?2004h\n";
        assert_eq!(test.resize(30, 3).len(), 6);
        test.receive(mode);
        assert_eq!(test.events(), [output("\x1b[?2004h")]);
        let wide = Size {
            columns: 30,
            rows: 3,
        };
        let state = state(wide, /* is_alternate */ false);
        test.reply(&[&[], &[], &[&state], &[], &["a"], &["a", "", ""]]);
        assert_eq!(test.events().len(), 1);
        // After a pause something is missing in between, so it has to wait for the screen.
        test.receive(&format!("%pause %4\n{mode}"));
        assert!(test.events().is_empty());
    }

    /// Somebody has split the window, and asking again wouldn't change that.
    #[test]
    fn takes_a_screen_of_another_size_if_it_has_to() {
        let mut test = Test::attached();
        let half = state(
            Size {
                columns: 20,
                rows: 1,
            },
            /* is_alternate */ false,
        );
        let next = test.reply(&[&[], &[], &[&half], &[], &["half"], &["half"]]);
        assert_eq!(next, "");
        assert!(screen(test.conversation.next_event().as_ref()).contains("half"));
    }

    #[test]
    fn goes_on_after_a_failure() {
        let mut test = Test::attached();
        assert_eq!(test.fail("can't do that"), "");
        test.receive("%output %4 more\n");
        assert_eq!(test.events(), [output("more")]);
        assert_eq!(test.resize(30, 3).len(), 6);
        let wide = Size {
            columns: 30,
            rows: 3,
        };
        let state = state(wide, /* is_alternate */ false);
        test.reply(&[&[], &[], &[&state], &[], &["new"], &["new", "", ""]]);
        assert!(screen(test.conversation.next_event().as_ref()).contains("new"));
    }

    #[test]
    #[cfg_attr(miri, ignore = "too many bytes")]
    fn ends_when_a_reply_never_ends() {
        let mut test = Test::created();
        test.receive("%begin 1 900 1\n");
        let line = "x".repeat(1 << 20) + "\n";
        for _ in 0..40 {
            test.receive(&line);
        }
        assert_eq!(test.events(), [CLOSED]);
    }

    #[test]
    fn catches_up_after_a_pause() {
        let mut test = Test::created();
        let request = commands(&test.receive("%pause %4\n"));
        assert_eq!(request.len(), 6);
        assert!(request.contains(&"refresh-client -A '%4:continue'".to_owned()));
    }

    #[test]
    fn shows_signs_of_life() {
        let mut test = Test::new();
        test.conversation = Conversation::new("tern-1", SIZE, 700, 2);
        assert!(test.second().is_empty() && test.second().is_empty());
        test.start("created");
        test.set_up();
        let mut signs = Vec::new();
        for _ in 0..4 {
            let sign = test.second();
            if !sign.is_empty() {
                signs.extend(sign);
                test.reply(&[&[]]);
            }
        }
        assert_eq!(
            signs,
            [
                "set-option -t %4 @tern_alive 1",
                "set-option -t %4 @tern_alive 2"
            ]
        );
    }

    /// The loop on the server would take Tern for gone otherwise.
    #[test]
    fn repeats_a_sign_of_life_that_fails() {
        let mut test = Test::created();
        let sign = |number| [format!("set-option -t %4 @tern_alive {number}")];
        for _ in 0..19 {
            assert!(test.second().is_empty());
        }
        assert_eq!(test.second(), sign(1));
        assert_eq!(
            test.fail("ambiguous option: "),
            "",
            "once a second, and not right away: it may never work"
        );
        assert_eq!(test.second(), sign(2));
        test.fail("ambiguous option: ");
        assert_eq!(test.second(), sign(3));
        test.reply(&[&[]]);
        assert!(test.second().is_empty());
    }

    /// The server was too busy, and leaves out the rest of the answer or all of it.
    #[test]
    fn asks_again_when_an_answer_is_cut_short() {
        for cut in ["", "%4|20|3|0|"] {
            let mut test = Test::new();
            test.start("attached");
            let again = commands(&test.reply(&[&[], &[cut]]));
            assert_eq!(again.len(), 2);
            assert!(again[1].contains(screen::FORMAT));
            assert!(!test.conversation.is_ready() && !test.conversation.has_failed());
            let request = test.set_up();

            let again = test.reply(&[&[], &[], &[cut], &[], &["$ "], &["$ ", "", ""]]);
            assert_eq!(again, request);
            assert!(test.events().is_empty());
            // It's still on its way, so this is part of it.
            test.receive("%output %4 early\n");
            let state = state(SIZE, /* is_alternate */ false);
            test.reply(&[&[], &[], &[&state], &[], &["$ "], &["$ ", "", ""]]);
            assert_eq!(test.events().len(), 1);
        }

        for cut in ["", "0 "] {
            let mut test = Test::created();
            let question = test.resize(20, 5);
            assert_eq!(commands(&test.reply(&[&[], &[cut]])), question);
            assert!(test.events().is_empty());
            test.reply(&[&[], &["0 2"]]);
            assert_eq!(test.events(), [Event::CursorRow(2)]);
            // For another size it's asked already.
            test.resize(20, 6);
            test.resize(20, 7);
            assert_eq!(test.reply(&[&[], &[cut]]), "");
            assert_eq!(test.fail("can't find window: %4"), "", "the window is gone");
        }
    }

    /// Something else must be wrong then.
    #[test]
    fn does_not_ask_forever() {
        let count = |test: &mut Test, replies: &[&[&str]]| {
            let mut count = 1;
            while !test.reply(replies).is_empty() {
                count += 1;
                assert!(count < 100);
            }
            count
        };
        let mut test = Test::new();
        test.start("created");
        assert_eq!(count(&mut test, &[&[], &["%4|20"]]), MOST_CUT_ANSWERS);
        assert!(test.conversation.has_failed());

        let mut test = Test::attached();
        let screen: [&[&str]; 6] = [&[], &[], &["%4|20"], &[], &["$ "], &["$ ", "", ""]];
        assert_eq!(count(&mut test, &screen), MOST_CUT_ANSWERS);
        // It goes on without what was there before.
        test.receive("%output %4 more\n");
        assert_eq!(test.events(), [output("more")]);

        let mut test = Test::created();
        test.resize(20, 5);
        assert_eq!(count(&mut test, &[&[], &["0 "]]), MOST_CUT_ANSWERS);
        // A whole answer ends the count.
        test.resize(20, 6);
        test.reply(&[&[], &["0 2"]]);
        assert_eq!(test.events(), [Event::CursorRow(2)]);
        test.resize(20, 7);
        assert_eq!(count(&mut test, &[&[], &["0 "]]), MOST_CUT_ANSWERS);
    }

    #[test]
    fn a_whole_answer_ends_the_count_of_cut_ones() {
        let mut test = Test::new();
        test.start("attached");
        for _ in 1..MOST_CUT_ANSWERS {
            assert!(!test.reply(&[&[], &["%4|20"]]).is_empty());
        }
        test.set_up();
        let state = state(SIZE, /* is_alternate */ false);
        for _ in 0..2 {
            for _ in 1..MOST_CUT_ANSWERS {
                assert!(
                    !test
                        .reply(&[&[], &[], &["%4|20"], &[], &["$ "], &["$ ", "", ""]])
                        .is_empty()
                );
            }
            assert!(test.events().is_empty());
            test.reply(&[&[], &[], &[&state], &[], &["$ "], &["$ ", "", ""]]);
            assert_eq!(test.events().len(), 1);
            test.conversation.redraw();
            assert_eq!(commands(&test.conversation.take_commands()).len(), 6);
        }
    }

    /// Up to tmux 3.6 that's possible, and it isn't an answer that was cut short.
    #[test]
    fn a_program_may_have_a_line_break_in_its_name() {
        let state = state(SIZE, /* is_alternate */ false).replace("|zsh|", "|two\nlines|");
        let mut test = Test::new();
        test.start("created");
        assert!(!test.reply(&[&[], &[&state]]).is_empty());
        assert!(test.conversation.is_ready());
    }

    #[test]
    fn gives_up_without_a_pane() {
        let mut test = Test::new();
        test.start("attached");
        let nothing = "|".repeat(screen::FORMAT.matches('|').count() - 2) + "box||";
        assert_eq!(test.reply(&[&[], &[&nothing]]), "");
        assert!(test.conversation.has_failed());
    }

    /// tmux can hold back replies until it hears something.
    #[test]
    fn asks_once_for_missing_replies() {
        let mut test = Test::created();
        assert!(test.second().is_empty());
        assert!(test.second().is_empty(), "nothing is missing");
        test.send_keys(b"x");
        assert!(!test.second().is_empty());
        assert!(test.second().is_empty());
        // Something comes, but not everything.
        test.reply(&[&[]]);
        assert!(test.second().is_empty());
        assert!(!test.second().is_empty());
        test.reply(&[&[], &[]]);
        assert!(test.second().is_empty());
        assert!(test.second().is_empty());
    }

    /// tmux can also hold back that it dropped output, and then the rest never comes.
    #[test]
    fn asks_once_after_output() {
        let mut test = Test::created();
        test.receive("%output %4 a\n");
        assert!(test.second().is_empty());
        assert!(!test.second().is_empty());
        test.reply(&[&[]]);
        for _ in 0..3 {
            assert!(test.second().is_empty());
        }
    }

    #[test]
    fn names_the_program() {
        let mut test = Test::created();
        for (value, name) in [
            ("vim", Some("vim")),
            ("/usr/bin/top", Some("top")),
            ("", None),
            ("coreutils", None),
        ] {
            test.receive(&format!(
                "%subscription-changed program $1 @1 0 %4 : {value}\n"
            ));
            let event = Event::Program(name.map(str::to_owned));
            assert_eq!(test.events(), [event]);
        }
    }

    #[test]
    fn says_why_there_is_no_session() {
        let mut test = Test::new();
        test.receive(&format!(
            "\n{MARKER} created\n%begin 1 1 0\nno space for a session\n%error 1 1 0\n"
        ));
        assert!(test.conversation.has_failed() && !test.conversation.is_ready());
        assert_eq!(test.conversation.failure_reason(), "no space for a session");
    }

    /// Some reasons come outside of the protocol, before tmux gives up.
    #[test]
    fn says_why_tmux_cannot_start() {
        let mut test = Test::new();
        test.receive(&format!(
            "Welcome!\n{MARKER} created\n/tmp/tmux-1 has\x1b[1m bad permissions\n"
        ));
        assert!(!test.conversation.has_failed());
        assert_eq!(
            test.conversation.failure_reason(),
            "/tmp/tmux-1 has [1m bad permissions"
        );
    }

    #[test]
    fn says_why_it_cannot_be_set_up() {
        let mut test = Test::new();
        test.start("created");
        assert_eq!(test.fail("unknown flag"), "");
        assert!(test.conversation.has_failed() && !test.conversation.is_ready());
        assert_eq!(test.conversation.failure_reason(), "unknown flag");
    }

    #[test]
    fn sends_long_input_in_pieces() {
        let mut test = Test::created();
        let bytes: Vec<u8> = (0..1000_u32).map(|number| number as u8).collect();
        let text = test.send_keys(&bytes);
        let mut typed = Vec::new();
        for line in text.lines() {
            let keys = line.strip_prefix("send-keys -t %4 -H ").unwrap();
            typed.extend(
                keys.split(' ')
                    .map(|key| u8::from_str_radix(key, 16).unwrap()),
            );
        }
        assert_eq!(typed, bytes);
        assert_eq!(text.lines().count(), 4);
        assert_eq!(test.conversation.requests.len(), 4);
    }
}
