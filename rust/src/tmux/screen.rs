//! Puts a pane's screen, as tmux has it, on a terminal that may show something else.

use super::server::Size;

/// Asks tmux for what [`State::parse`] reads.
///
/// A variable that a version doesn't have comes out empty. The title is the last, since it can have
/// anything in it. Then the pane's ID comes again, for [`is_cut_short`]. That only works if none of
/// the variables is inside another.
pub const FORMAT: &str = concat!(
    "#{pane_id}|#{pane_width}|#{pane_height}|#{history_size}|#{cursor_x}|#{cursor_y}|",
    "#{alternate_on}|#{alternate_saved_x}|#{alternate_saved_y}|#{cursor_flag}|#{insert_flag}|",
    "#{keypad_cursor_flag}|#{keypad_flag}|#{origin_flag}|#{wrap_flag}|#{mouse_standard_flag}|",
    "#{mouse_button_flag}|#{mouse_all_flag}|#{mouse_utf8_flag}|#{mouse_sgr_flag}|",
    "#{scroll_region_upper}|#{scroll_region_lower}|#{bracket_paste_flag}|",
    "#{pane_current_command}|#{host}|#{pane_title}|#{pane_id}",
);

/// How many fields the format has before the second ID.
const FIELD_COUNT: usize = 26;

/// Clears everything that `ESC c` clears, and what SwiftTerm keeps in spite of it.
///
/// That's the alternate screen, mouse reporting and the cursor. It starts with SUB, in case the
/// output before it stopped inside an escape sequence.
const RESET: &str = "\x1a\x1b[?1047h\x1b[?1047l\x1bc\x1b[H\x1b[?1005;1006;1015;1016;45l\
    \x1b[4l\x1b[?25h";

/// Clears what tmux can't tell: focus reporting, the shape of the cursor and the palette.
const RESET_OF_UNKNOWNS: &str = "\x1b[?1004l\x1b[0 q\x1b]104\x07";

/// Turns off colors and attributes, and goes back to the first character set.
const PLAIN: &str = "\x0f\x1b[m";

/// A place on the screen, counted from 0.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Position {
    pub column: usize,
    pub row: usize,
}

/// The rows that scroll, from the first to the last.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Region {
    pub top: usize,
    pub bottom: usize,
}

/// Where a pane is and what its program set, apart from the text in it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct State {
    /// The pane's ID, such as `%0`.
    pub pane: String,
    pub size: Size,
    /// How many lines have scrolled off the top.
    pub history_size: usize,
    pub cursor: Position,
    /// A full-screen program is open: the pane shows the alternate screen.
    pub is_alternate: bool,
    /// Where the cursor was on the main screen when the program started.
    pub saved_cursor: Position,
    pub shows_cursor: bool,
    pub inserts: bool,
    pub has_application_cursor_keys: bool,
    pub has_application_keypad: bool,
    pub is_origin_relative: bool,
    pub wraps: bool,
    /// The mouse modes that are on, as the numbers a program sets them with.
    pub mouse_modes: Vec<u32>,
    pub scroll_region: Region,
    pub pastes_in_brackets: bool,
    pub title: String,
}

/// Whether the answer to [`FORMAT`] stops before its end, because the server was too busy.
///
/// It doesn't if there's no pane: then the fields are all there, but the pane's are empty.
#[must_use]
pub fn is_cut_short(line: &[u8]) -> bool {
    let line = String::from_utf8_lossy(line);
    let Some((pane, rest)) = line.split_once('|') else {
        return true;
    };
    !rest
        .strip_suffix(pane)
        .is_some_and(|rest| rest.ends_with('|'))
}

impl State {
    /// Reads the answer to [`FORMAT`]. `None` if it isn't complete, or if there's no pane.
    #[must_use]
    pub fn parse(line: &[u8]) -> Option<Self> {
        if is_cut_short(line) {
            return None;
        }
        let line = String::from_utf8_lossy(line);
        let (line, _) = line.rsplit_once('|')?;
        let fields: Vec<_> = line.splitn(FIELD_COUNT, '|').collect();
        let [
            pane,
            columns,
            rows,
            history_size,
            cursor_x,
            cursor_y,
            alternate_on,
            saved_x,
            saved_y,
            cursor_flag,
            insert_flag,
            keypad_cursor_flag,
            keypad_flag,
            origin_flag,
            wrap_flag,
            mouse_standard_flag,
            mouse_button_flag,
            mouse_all_flag,
            mouse_utf8_flag,
            mouse_sgr_flag,
            region_upper,
            region_lower,
            bracket_paste_flag,
            command,
            host,
            title,
        ] = fields[..]
        else {
            return None;
        };
        let id = pane.strip_prefix('%')?;
        if id.is_empty() || !id.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        // Far more than any real one, and too small to overflow in what is worked out from it.
        let number = |text: &str| text.parse().unwrap_or(0_usize).min(1 << 24);
        let flag = |text| number(text) != 0;
        let size = Size {
            columns: number(columns),
            rows: number(rows),
        };
        if size.columns == 0 || size.rows == 0 {
            return None;
        }
        let mouse_modes = [
            (mouse_standard_flag, 1000),
            (mouse_button_flag, 1002),
            (mouse_all_flag, 1003),
            (mouse_utf8_flag, 1005),
            (mouse_sgr_flag, 1006),
        ];
        Some(Self {
            pane: pane.to_owned(),
            size,
            history_size: number(history_size),
            cursor: Position {
                column: number(cursor_x),
                row: number(cursor_y),
            },
            is_alternate: flag(alternate_on),
            saved_cursor: Position {
                column: number(saved_x),
                row: number(saved_y),
            },
            shows_cursor: flag(cursor_flag),
            inserts: flag(insert_flag),
            has_application_cursor_keys: flag(keypad_cursor_flag),
            has_application_keypad: flag(keypad_flag),
            is_origin_relative: flag(origin_flag),
            wraps: flag(wrap_flag),
            mouse_modes: mouse_modes
                .into_iter()
                .filter_map(|(text, mode)| flag(text).then_some(mode))
                .collect(),
            scroll_region: Region {
                top: number(region_upper),
                bottom: number(region_lower),
            },
            // Only new versions say. These programs all turn it on, and they understand a paste in
            // brackets even when it's off.
            pastes_in_brackets: if bracket_paste_flag.is_empty() {
                matches!(command, "bash" | "zsh" | "fish" | "vim" | "nvim")
            } else {
                flag(bracket_paste_flag)
            },
            // As long as no program has set one, it's the name of the server.
            title: if title == host {
                String::new()
            } else {
                title.replace(char::is_control, "")
            },
        })
    }
}

/// A pane as tmux captured it.
#[derive(Debug, Clone)]
pub struct Screen<'reply> {
    pub state: State,
    /// The scrollback and the main screen from the top down, with the rows of a long line joined.
    ///
    /// While the alternate screen is showing, the last `saved_row_count` lines are the rows of the
    /// main screen behind it.
    pub lines: Vec<&'reply [u8]>,
    pub saved_row_count: usize,
    /// Every row of the screen that is showing.
    pub visible_rows: Vec<&'reply [u8]>,
}

impl Screen<'_> {
    /// What to print on a terminal of the pane's size to make it look and act like the pane.
    ///
    /// `is_redraw` is for a terminal that has shown all of the pane's output so far, and only needs
    /// it laid out again. It then keeps what tmux can't tell.
    #[must_use]
    pub fn render(&self, is_redraw: bool) -> Vec<u8> {
        let state = &self.state;
        let mut output = Output(RESET.into());
        if !is_redraw {
            output.add(RESET_OF_UNKNOWNS);
        }
        // tmux writes line drawing as SO and SI, which switch to a second character set and back.
        output.add("\x1b)0");

        let mut style = TextStyle::default();
        for (index, line) in self.lines.iter().enumerate() {
            // A new row takes the background color of the moment.
            if index > 0 {
                output.add("\x1b[m\r\n");
            }
            if index + self.saved_row_count == self.lines.len() {
                // The scrollback and the saved screen were captured one by one, each from nothing.
                output.add("\x0f");
                style = TextStyle::default();
            }
            output.add(&style.sequence());
            style.read(line);
            output.0.extend_from_slice(if self.fits_in_a_row(line) {
                style.trim(line)
            } else {
                line
            });
        }
        output.add(PLAIN);
        if state.is_alternate {
            // The main screen has the size it had when the program started, and it ends at the
            // bottom, unless there's too little to fill it.
            let filled = self.lines.len().min(state.size.rows);
            let Position { column, row } = state.saved_cursor;
            let row = (filled + row).saturating_sub(self.saved_row_count);
            output.move_cursor(state.size, Position { column, row });
            // Saves the cursor for when the program ends.
            output.add("\x1b[?1049h");
        }

        // The rows once more, each in its place. Joined lines come without colors past the end of
        // their text, and only fit if tmux and SwiftTerm agree on the width of every character.
        output.add("\x1b[?7l");
        let mut style = TextStyle::default();
        let mut cursor_row = Vec::new();
        let rows = self.visible_rows.iter().take(state.size.rows);
        for (index, row) in rows.enumerate() {
            let start = style.sequence();
            style.read(row);
            let start_of_row = Position {
                column: 0,
                row: index,
            };
            output.move_cursor(state.size, start_of_row);
            output.add("\x1b[m\x1b[K");
            if index == state.cursor.row {
                // The space after a prompt is how Tern knows one.
                cursor_row = [start.as_bytes(), row].concat();
                output.0.extend_from_slice(&cursor_row);
            } else {
                output.add(&start);
                output.0.extend_from_slice(style.trim(row));
            }
        }
        output.add(PLAIN);
        self.set_modes(&mut output, &cursor_row);
        output.0
    }

    /// Sets the modes, and puts the cursor in its place.
    fn set_modes(&self, output: &mut Output, cursor_row: &[u8]) {
        let state = &self.state;
        if !state.title.is_empty() {
            output.add(&format!("\x1b]2;{}\x07", state.title));
        }
        if state.inserts {
            output.add("\x1b[4h");
        }
        if state.has_application_keypad {
            output.add("\x1b=");
        }
        let modes = [
            (state.wraps, 7),
            (state.has_application_cursor_keys, 1),
            (state.pastes_in_brackets, 2004),
        ];
        let modes = modes
            .into_iter()
            .filter_map(|(is_on, mode)| is_on.then_some(mode))
            .chain(state.mouse_modes.iter().copied());
        for mode in modes {
            output.add(&format!("\x1b[?{mode}h"));
        }
        // Setting the region moves the cursor, and the cursor's position depends on the origin.
        let Region { top, bottom } = state.scroll_region;
        if top > 0 || bottom + 1 < state.size.rows {
            output.add(&format!("\x1b[{};{}r", top + 1, bottom + 1));
        }
        let cursor = state.cursor;
        if cursor.column >= state.size.columns && state.wraps {
            // The next character goes on the next row. Only writing the full row gets the cursor
            // there.
            let start_of_row = Position {
                column: 0,
                ..cursor
            };
            output.move_cursor(state.size, start_of_row);
            output.0.extend_from_slice(cursor_row);
            output.add(PLAIN);
        } else {
            output.move_cursor(state.size, cursor);
        }
        if state.is_origin_relative {
            output.add("\x1b[?6h");
        }
        if !state.shows_cursor {
            output.add("\x1b[?25l");
        }
    }

    /// False if a line may go on in a second row, which then has to stay, even if it's all spaces.
    fn fits_in_a_row(&self, line: &[u8]) -> bool {
        let mut width = 0;
        let mut is_in_sequence = false;
        for byte in line {
            match byte {
                0x1b => is_in_sequence = true,
                // Captured text has no other sequences than colors, and links, which end in a
                // backslash.
                b'm' | b'\\' if is_in_sequence => is_in_sequence = false,
                _ if is_in_sequence => {}
                b'\t' => width += 8,
                // No character is wider than it's long.
                _ => width += 1,
            }
        }
        width <= self.state.size.columns
    }
}

/// What to print, as far as it's known.
struct Output(Vec<u8>);

impl Output {
    fn add(&mut self, text: &str) {
        self.0.extend_from_slice(text.as_bytes());
    }

    /// Moves the cursor to a position, or as far as the screen goes.
    fn move_cursor(&mut self, size: Size, position: Position) {
        let row = position.row.min(size.rows - 1) + 1;
        let column = position.column.min(size.columns - 1) + 1;
        self.add(&format!("\x1b[{row};{column}H"));
    }
}

/// The attributes in captured text, the way tmux writes them. It takes them all back with a 0.
///
/// 5:3 is an overline, which should be 53.
const ATTRIBUTES: [&str; 14] = [
    "1", "2", "3", "4", "5", "7", "8", "9", "4:2", "4:3", "4:4", "4:5", "5:3", "53",
];

/// No color takes this many bytes to say.
const LONGEST_COLOR: usize = 32;

/// The colors and attributes that captured text leaves on.
///
/// A captured line only says what is different from the line before it. Since this is repeated on
/// every line, it only takes what tmux writes, or a server could make a huge screen out of little.
#[derive(Debug, Default, PartialEq, Eq)]
struct TextStyle {
    attributes: Vec<&'static str>,
    foreground: Option<String>,
    background: Option<String>,
    underline: Option<String>,
}

impl TextStyle {
    /// What turns the same on, from nothing.
    fn sequence(&self) -> String {
        let colors = [&self.foreground, &self.background, &self.underline];
        let colors = colors.into_iter().flatten().map(String::as_str);
        let codes: Vec<_> = self.attributes.iter().copied().chain(colors).collect();
        if codes.is_empty() {
            String::new()
        } else {
            format!("\x1b[{}m", codes.join(";"))
        }
    }

    /// Leaves out the spaces at the end of a line that ends in this style, if they can't be seen.
    ///
    /// tmux fills up lines with them, and they'd end up in what the user copies.
    fn trim<'a>(&self, line: &'a [u8]) -> &'a [u8] {
        if *self != Self::default() {
            return line;
        }
        let end = line.iter().rposition(|&byte| byte != b' ');
        &line[..end.map_or(0, |last| last + 1)]
    }

    /// Follows the SGR sequences (`ESC [ … m`) in some text.
    fn read(&mut self, text: &[u8]) {
        let sequences = text.split(|&byte| byte == 0x1b).skip(1);
        for sequence in sequences {
            let Some(sequence) = sequence.strip_prefix(b"[") else {
                continue;
            };
            let is_parameter = |byte: &u8| matches!(byte, b'0'..=b';');
            let end = sequence.iter().position(|byte| !is_parameter(byte));
            if let Some(end) = end
                && sequence[end] == b'm'
            {
                self.apply(&String::from_utf8_lossy(&sequence[..end]));
            }
        }
    }

    fn apply(&mut self, parameters: &str) {
        let color = |text: String| Some(text).filter(|text| text.len() <= LONGEST_COLOR);
        let codes: Vec<_> = parameters.split(';').collect();
        let mut rest = codes.as_slice();
        while let [code, after @ ..] = rest {
            rest = after;
            let number = code.split(':').next();
            let number: i32 = number.and_then(|number| number.parse().ok()).unwrap_or(0);
            match number {
                0 => *self = Self::default(),
                38 | 48 | 58 => {
                    // The rest of the color is in the next codes, as in 38;5;n or 38;2;r;g;b. It
                    // can also come in one piece, as 38:2::r:g:b.
                    let count = match after.first() {
                        _ if code.contains(':') => 0,
                        Some(&"5") => 2,
                        Some(&"2") => 4,
                        _ => 0,
                    };
                    let count = count.min(after.len());
                    let color = color(codes_from(code, &after[..count]));
                    rest = &after[count..];
                    match number {
                        38 => self.foreground = color,
                        48 => self.background = color,
                        _ => self.underline = color,
                    }
                }
                39 => self.foreground = None,
                49 => self.background = None,
                59 => self.underline = None,
                30..=37 | 90..=97 => self.foreground = color((*code).to_owned()),
                40..=47 | 100..=107 => self.background = color((*code).to_owned()),
                _ => {
                    let attribute = ATTRIBUTES.iter().find(|attribute| *attribute == code);
                    if let Some(attribute) = attribute
                        && !self.attributes.contains(attribute)
                    {
                        self.attributes.push(attribute);
                    }
                }
            }
        }
    }
}

/// Puts the codes of one color back together.
fn codes_from(first: &str, rest: &[&str]) -> String {
    [&[first], rest].concat().join(";")
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::{env, fs};

    use super::*;

    fn bytes<'a>(lines: &[&'a str]) -> Vec<&'a [u8]> {
        lines.iter().map(|line| line.as_bytes()).collect()
    }

    /// A pane of 10 columns and 4 rows with the cursor at this place, and nothing special going on.
    fn state(column: usize, row: usize) -> State {
        State {
            pane: "%0".to_owned(),
            size: Size {
                columns: 10,
                rows: 4,
            },
            history_size: 0,
            cursor: Position { column, row },
            is_alternate: false,
            saved_cursor: Position { column: 0, row: 0 },
            shows_cursor: true,
            inserts: false,
            has_application_cursor_keys: false,
            has_application_keypad: false,
            is_origin_relative: false,
            wraps: true,
            mouse_modes: Vec::new(),
            scroll_region: Region { top: 0, bottom: 3 },
            pastes_in_brackets: false,
            title: String::new(),
        }
    }

    fn screen<'a>(state: State, lines: &[&'a str], visible_rows: &[&'a str]) -> Screen<'a> {
        Screen {
            state,
            lines: bytes(lines),
            saved_row_count: 0,
            visible_rows: bytes(visible_rows),
        }
    }

    /// The screens that `TmuxScreenTests` in Swift puts on a real terminal, by name.
    fn screens() -> BTreeMap<&'static str, String> {
        let nothing = ["", "", "", ""];
        let padded = ["ab        ", "\x1b[41m  ", "\x1b[49mc   ", "$         "];
        let boxes = ["\x0elqk\x0flqk", "", "", ""];
        let prompt = screen(
            state(2, 3),
            &["one", "two", "a long line of text", "four", "$"],
            &["a long lin", "e of text ", "four", "$ "],
        );
        let short = screen(state(2, 1), &["hi", "$", "", ""], &["hi", "$ ", "", ""]);
        let program = Screen {
            saved_row_count: 4,
            ..screen(
                State {
                    is_alternate: true,
                    saved_cursor: Position { column: 4, row: 3 },
                    shows_cursor: false,
                    has_application_cursor_keys: true,
                    mouse_modes: vec![1002, 1006],
                    scroll_region: Region { top: 0, bottom: 2 },
                    ..state(1, 2)
                },
                &["old", "one", "two", "three", "$ vi"],
                &["text", "~", "~", "\x1b[7mstatus    "],
            )
        };
        let full_row = screen(
            state(10, 0),
            &["0123456789", "", "", ""],
            &["0123456789", "", "", ""],
        );
        let padding = screen(
            state(2, 3),
            &[&["old       "], &padded[..]].concat(),
            &padded,
        );
        let long_padding = screen(
            state(0, 1),
            &["x            ", "\x1b[1my\x1b[0m         ", "", "", ""],
            &["y         ", "", "", ""],
        );
        let saved_colors = Screen {
            saved_row_count: 4,
            ..screen(
                State {
                    is_alternate: true,
                    ..state(0, 0)
                },
                &["\x1b[31mred", "plain", "", "", ""],
                &nothing,
            )
        };
        let long_color = screen(
            state(0, 3),
            &["up \x1b[31mred", "more", "still", "\x1b[39mplain", ""],
            &["\x1b[31mmore", "still", "\x1b[39mplain", ""],
        );
        // The cursor's row counts from the top of the screen, whatever the origin.
        let modes = screen(
            State {
                inserts: true,
                has_application_keypad: true,
                is_origin_relative: true,
                scroll_region: Region { top: 1, bottom: 2 },
                pastes_in_brackets: true,
                title: "a | title".to_owned(),
                ..state(1, 1)
            },
            &["one", "two", "three", "four"],
            &["one", "two", "three", "four"],
        );
        let empty = screen(state(0, 0), &nothing, &nothing);
        [
            (
                "prompt with scrollback",
                prompt.render(/* is_redraw */ false),
            ),
            ("short screen", short.render(/* is_redraw */ false)),
            ("full-screen program", program.render(/* is_redraw */ false)),
            ("full row", full_row.render(/* is_redraw */ false)),
            ("full row, redrawn", full_row.render(/* is_redraw */ true)),
            ("padding", padding.render(/* is_redraw */ false)),
            (
                "padding that fills a row",
                long_padding.render(/* is_redraw */ false),
            ),
            (
                "colored scrollback",
                saved_colors.render(/* is_redraw */ false),
            ),
            (
                "color over many lines",
                long_color.render(/* is_redraw */ false),
            ),
            (
                "line drawing",
                screen(state(0, 1), &boxes, &boxes).render(/* is_redraw */ false),
            ),
            ("modes", modes.render(/* is_redraw */ false)),
            ("empty", empty.render(/* is_redraw */ false)),
            ("empty, redrawn", empty.render(/* is_redraw */ true)),
        ]
        .into_iter()
        .map(|(name, output)| (name, String::from_utf8(output).unwrap()))
        .collect()
    }

    /// Only a terminal can say whether these are right, and that's in Swift. So its tests get them
    /// from a file.
    #[test]
    #[cfg_attr(miri, ignore = "reads a file")]
    fn screens_for_swift_are_current() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../llm-sshTests/TmuxScreens.json"
        );
        let current = serde_json::to_string_pretty(&screens()).unwrap() + "\n";
        if env::var_os("UPDATE_SCREENS").is_some() {
            fs::write(path, &current).unwrap();
        }
        assert!(
            fs::read_to_string(path).unwrap_or_default() == current,
            "TmuxScreens.json is out of date: run UPDATE_SCREENS=1 cargo test screens_for_swift, \
             and then the TmuxScreenTests in Swift"
        );
    }

    #[test]
    fn a_redraw_keeps_what_tmux_cannot_tell() {
        let screen = screen(state(0, 0), &[], &[]);
        let resets_focus = |is_redraw| {
            let output = String::from_utf8(screen.render(is_redraw)).unwrap();
            output.contains("\x1b[?1004l")
        };
        assert!(resets_focus(/* is_redraw */ false));
        assert!(!resets_focus(/* is_redraw */ true));
    }

    #[test]
    fn reads_the_state_of_a_pane() {
        let line = "%12|80|24|7|3|9|1|2|22|0|1|1|1|1|0|0|1|0|0|1|1|20|1|vim|box|a | title\x07|%12";
        let expected = State {
            pane: "%12".to_owned(),
            size: Size {
                columns: 80,
                rows: 24,
            },
            history_size: 7,
            cursor: Position { column: 3, row: 9 },
            is_alternate: true,
            saved_cursor: Position { column: 2, row: 22 },
            shows_cursor: false,
            inserts: true,
            has_application_cursor_keys: true,
            has_application_keypad: true,
            is_origin_relative: true,
            wraps: false,
            mouse_modes: vec![1002, 1006],
            scroll_region: Region { top: 1, bottom: 20 },
            pastes_in_brackets: true,
            title: "a | title".to_owned(),
        };
        assert_eq!(State::parse(line.as_bytes()), Some(expected));
        for other in [
            "can't find pane",
            "",
            "%|80|24|%",
            &line.replace("|80|", "|0|"),
        ] {
            assert_eq!(State::parse(other.as_bytes()), None, "from {other:?}");
        }
        let state = State::parse(line.replace("a | title\x07", "box").as_bytes()).unwrap();
        assert_eq!(state.title, "");
        let fields: Vec<_> = FORMAT.split('|').collect();
        assert_eq!(fields.len(), FIELD_COUNT + 1, "the ID comes once more");
        for field in fields {
            assert_eq!(field.matches('#').count(), 1, "{field}");
        }
    }

    /// tmux stops before one of the variables, or at the start.
    #[test]
    fn knows_an_answer_that_was_cut_short() {
        let line = "%1|80|24|0|0|0|0|0|0|1|0|0|0|0|1|0|0|0|0|0|0|23||zsh|box|a|b%1|%1";
        assert!(State::parse(line.as_bytes()).is_some());
        assert!(!is_cut_short(line.as_bytes()));
        for (end, _) in line.match_indices('|') {
            let start = &line[..=end];
            assert!(is_cut_short(start.as_bytes()), "{start}");
            assert_eq!(State::parse(start.as_bytes()), None, "{start}");
        }
        assert!(is_cut_short(b""));
        // The pane is gone, and asking again wouldn't help.
        let nothing = "|".repeat(FIELD_COUNT - 2) + "box||";
        assert!(!is_cut_short(nothing.as_bytes()));
        assert_eq!(State::parse(nothing.as_bytes()), None);
    }

    /// Nobody has such a terminal, but it mustn't crash the app.
    #[test]
    fn absurd_numbers_do_no_harm() {
        let (large, small) = (usize::MAX, isize::MIN);
        let line =
            format!("%1|80|24|{large}|{large}|{large}|1|{large}|{large}|1|0|0|0|0|1|0|0|0|0|0|")
                + &format!("{large}|{large}||zsh|||%1");
        let state = State::parse(line.as_bytes()).unwrap();
        assert!(
            state.saved_cursor.row > 1000 && state.scroll_region.top > 1000,
            "the largest number still counts as a large one"
        );
        let screen = Screen {
            state,
            lines: vec![b""],
            saved_row_count: 1,
            visible_rows: Vec::new(),
        };
        assert!(!screen.render(/* is_redraw */ false).is_empty());
        let line = line.replace(&large.to_string(), &small.to_string());
        let state = State::parse(line.as_bytes()).unwrap();
        let corner = Position { column: 0, row: 0 };
        assert_eq!(state.cursor, corner, "below zero is as good as nothing");
    }

    /// Only tmux 3.7 and later say whether a program wants its pastes in brackets.
    #[test]
    fn guesses_about_pastes() {
        for (program, is_bracketed) in [
            ("zsh", true),
            ("vim", true),
            ("python3", false),
            ("cat", false),
        ] {
            let line = format!("%1|80|24|0|0|0|0|0|0|1|0|0|0|0|1|0|0|0|0|0|0|23||{program}|||%1");
            let state = State::parse(line.as_bytes()).unwrap();
            assert_eq!(state.pastes_in_brackets, is_bracketed, "for {program}");
        }
    }

    #[test]
    fn follows_text_styles() {
        for (text, sequence) in [
            ("plain", ""),
            ("\x1b[1;31mx", "\x1b[1;31m"),
            ("\x1b[1;31mx\x1b[0m", ""),
            ("\x1b[1mx\x1b[m", ""),
            ("\x1b[38;5;200;48;2;1;2;3mx", "\x1b[38;5;200;48;2;1;2;3m"),
            ("\x1b[38;5;1mx\x1b[39;4m", "\x1b[4m"),
            ("\x1b[97;101mx\x1b[49m", "\x1b[97m"),
            ("\x1b[4:3;58:5:9mx", "\x1b[4:3;58:5:9m"),
            ("\x1b[5:3mx", "\x1b[5:3m"),
            ("\x1b[38;5m", "\x1b[38;5m"),
            // Not about text: this one moves the cursor.
            ("\x1b[31Hx", ""),
            ("\x1b[31", ""),
        ] {
            let mut style = TextStyle::default();
            style.read(text.as_bytes());
            assert_eq!(style.sequence(), sequence, "from {text:?}");
        }
    }

    /// It's repeated on every line, so a server mustn't be able to make it long.
    #[test]
    fn text_styles_stay_short() {
        let codes = |codes: &mut dyn Iterator<Item = String>| {
            let codes: Vec<_> = codes.collect();
            codes.join(";")
        };
        let zeros = "0".repeat(100);
        for text in [
            codes(&mut (300..400).map(|code| code.to_string())),
            codes(&mut (1..50).map(|length| "0".repeat(length) + "4")),
            codes(&mut (6..100).map(|kind| format!("4:{kind}"))),
            format!("{zeros}31;{zeros}101"),
            format!("38;5;{zeros}1;48:2::{zeros}:1:2;58;2;{zeros};0;0"),
        ] {
            let mut style = TextStyle::default();
            style.read(format!("\x1b[{text}m").as_bytes());
            assert_eq!(style.sequence(), "", "from {text:?}");
        }
    }
}
