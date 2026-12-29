import Foundation

/// A pane as tmux has it, to put the same on a terminal that starts out empty.
nonisolated struct TmuxScreen: Equatable, Sendable {
  /// Where a pane is and what its program set, apart from the text in it.
  struct State: Equatable, Sendable {
    var pane = ""
    var columns = 80
    var rows = 24
    /// How many lines have scrolled off the top.
    var historySize = 0
    var cursorX = 0
    var cursorY = 0
    /// A full-screen program is open: the pane shows the alternate screen.
    var isAlternate = false
    /// Where the cursor was on the main screen when the program started.
    var savedX = 0
    var savedY = 0
    var showsCursor = true
    var inserts = false
    var hasApplicationCursorKeys = false
    var hasApplicationKeypad = false
    var isOriginRelative = false
    var wraps = true
    /// The mouse modes that are on, as the numbers a program sets them with.
    var mouseModes: [Int] = []
    var scrollTop = 0
    var scrollBottom = 23
    var pastesInBrackets = false
    var title = ""

    /// What `init(_:)` reads, for tmux to fill in.
    ///
    /// A variable that a version doesn't have comes out empty. The title is the last, since it can
    /// have anything in it, and is left out while it's only the name of the server.
    static let format =
      ([
        "pane_id", "pane_width", "pane_height", "history_size", "cursor_x", "cursor_y",
        "alternate_on", "alternate_saved_x", "alternate_saved_y", "cursor_flag", "insert_flag",
        "keypad_cursor_flag", "keypad_flag", "origin_flag", "wrap_flag", "mouse_standard_flag",
        "mouse_button_flag", "mouse_all_flag", "mouse_utf8_flag", "mouse_sgr_flag",
        "scroll_region_upper", "scroll_region_lower", "bracket_paste_flag", "pane_current_command",
      ].map { "#{\($0)}" } + ["#{?#{==:#{pane_title},#{host}},,#{pane_title}}"])
      .joined(separator: "|")

    init() {}

    init?(_ line: [UInt8]) {
      let fields = String(decoding: line, as: UTF8.self)
        .split(separator: "|", maxSplits: 24, omittingEmptySubsequences: false)
        .map(String.init)
      guard fields.count == 25, fields[0].wholeMatch(of: /%\d+/) != nil else { return nil }
      // Far more than any real one, and too small to overflow in what is worked out from it.
      func number(_ index: Int) -> Int { min(max(Int(fields[index]) ?? 0, 0), 1 << 24) }
      func flag(_ index: Int) -> Bool { number(index) != 0 }
      pane = fields[0]
      columns = number(1)
      rows = number(2)
      guard columns > 0, rows > 0 else { return nil }
      historySize = number(3)
      cursorX = number(4)
      cursorY = number(5)
      isAlternate = flag(6)
      savedX = number(7)
      savedY = number(8)
      showsCursor = flag(9)
      inserts = flag(10)
      hasApplicationCursorKeys = flag(11)
      hasApplicationKeypad = flag(12)
      isOriginRelative = flag(13)
      wraps = flag(14)
      mouseModes = [(15, 1000), (16, 1002), (17, 1003), (18, 1005), (19, 1006)]
        .filter { flag($0.0) }.map(\.1)
      scrollTop = number(20)
      scrollBottom = number(21)
      // Only new versions say. These programs all turn it on, and they understand a paste in
      // brackets even when it's off.
      let bracketing = ["bash", "zsh", "fish", "vim", "nvim"]
      pastesInBrackets = fields[22].isEmpty ? bracketing.contains(fields[23]) : flag(22)
      title = fields[24].filter {
        !$0.unicodeScalars.contains { $0.properties.generalCategory == .control }
      }
    }
  }

  var state: State
  /// The scrollback and the main screen from the top down, with the rows of a long line joined.
  ///
  /// While the alternate screen is showing, the last `savedRowCount` lines are the rows of the main
  /// screen behind it.
  var lines: [[UInt8]]
  var savedRowCount = 0
  /// Every row of the screen that is showing.
  var visibleRows: [[UInt8]]
  /// The start of an escape sequence whose end is still to come.
  var unfinished: [UInt8] = []
  /// Whether the terminal has shown all of the pane's output so far, and only needs it laid out
  /// again.
  ///
  /// It then knows some things that tmux can't tell, and keeps them.
  var isRedraw = false
  /// The flags of the Kitty keyboard protocol, which tmux doesn't know.
  var keyboardFlags = 0

  /// Clears everything that `ESC c` clears, and what SwiftTerm keeps in spite of it.
  ///
  /// That's the alternate screen, mouse reporting and the cursor. It starts with SUB, in case the
  /// output before it stopped inside an escape sequence.
  private static let reset =
    "\u{1A}\u{1B}[?1047h\u{1B}[?1047l\u{1B}c\u{1B}[H\u{1B}[?1005;1006;1015;1016;45l"
    + "\u{1B}[4l\u{1B}[?25h"
  /// Clears what tmux can't tell: focus reporting, the shape of the cursor and the palette.
  private static let resetOfUnknowns = "\u{1B}[?1004l\u{1B}[0 q\u{1B}]104\u{7}"

  /// What to print on a terminal of the pane's size to make it look and act like the pane.
  var output: [UInt8] {
    var output = Array((Self.reset + (isRedraw ? "" : Self.resetOfUnknowns)).utf8)
    func add(_ text: String) { output += text.utf8 }
    func moveCursor(x: Int, y: Int) {
      add("\u{1B}[\(min(max(y, 0), state.rows - 1) + 1);\(min(max(x, 0), state.columns - 1) + 1)H")
    }
    // tmux writes line drawing as SO and SI, which switch to a second character set and back.
    add("\u{1B})0")

    var style = TextStyle()
    for (index, line) in lines.enumerated() {
      // A new row takes the background color of the moment.
      if index > 0 { add("\u{1B}[m\r\n") }
      if index == lines.count - savedRowCount {
        // The scrollback and the saved screen were captured one by one, each from nothing.
        add("\u{F}")
        style = TextStyle()
      }
      output += style.sequence
      style.read(line)
      output += fitsInARow(line) ? style.trim(line) : line[...]
    }
    add("\u{F}\u{1B}[m")
    if state.isAlternate {
      // The main screen has the size it had when the program started, and it ends at the bottom,
      // unless there's too little to fill it.
      let above = min(lines.count, state.rows) - savedRowCount
      moveCursor(x: state.savedX, y: above + state.savedY)
      // Saves the cursor for when the program ends.
      add("\u{1B}[?1049h")
    }

    // The rows once more, each in its place. Joined lines come without colors past the end of their
    // text, and only fit if tmux and SwiftTerm agree on the width of every character.
    add("\u{1B}[?7l")
    style = TextStyle()
    var cursorRow: [UInt8] = []
    for (index, row) in visibleRows.prefix(state.rows).enumerated() {
      let start = style.sequence
      style.read(row)
      moveCursor(x: 0, y: index)
      add("\u{1B}[m\u{1B}[K")
      if index == state.cursorY {
        // The space after a prompt is how Tern knows one.
        cursorRow = start + row
        output += cursorRow
      } else {
        output += start + style.trim(row)
      }
    }
    add("\u{F}\u{1B}[m")

    if !state.title.isEmpty { add("\u{1B}]2;\(state.title)\u{7}") }
    if state.inserts { add("\u{1B}[4h") }
    if state.hasApplicationKeypad { add("\u{1B}=") }
    let modes =
      (state.wraps ? [7] : []) + (state.hasApplicationCursorKeys ? [1] : []) + state.mouseModes
      + (state.pastesInBrackets ? [2004] : [])
    for mode in modes { add("\u{1B}[?\(mode)h") }
    if keyboardFlags != 0 { add("\u{1B}[=\(keyboardFlags)u") }
    // Setting the region moves the cursor, and the cursor's position depends on the origin.
    if state.scrollTop > 0 || state.scrollBottom < state.rows - 1 {
      add("\u{1B}[\(state.scrollTop + 1);\(state.scrollBottom + 1)r")
    }
    if state.cursorX >= state.columns, state.wraps {
      // The next character goes on the next row. Only writing the full row gets the cursor there.
      moveCursor(x: 0, y: state.cursorY)
      output += cursorRow
      add("\u{F}\u{1B}[m")
    } else {
      moveCursor(x: state.cursorX, y: state.cursorY)
    }
    if state.isOriginRelative { add("\u{1B}[?6h") }
    if !state.showsCursor { add("\u{1B}[?25l") }
    return output + unfinished
  }

  /// False if a line may go on in a second row, which then has to stay, even if it's all spaces.
  private func fitsInARow(_ line: [UInt8]) -> Bool {
    var width = 0
    var isInSequence = false
    for byte in line {
      switch byte {
      case 0x1B: isInSequence = true
      // Captured text has no other sequences than colors, and links, which end in a backslash.
      case UInt8(ascii: "m") where isInSequence, UInt8(ascii: "\\") where isInSequence:
        isInSequence = false
      case _ where isInSequence: continue
      case 0x09: width += 8
      // No character is wider than it's long.
      default: width += 1
      }
    }
    return width <= state.columns
  }
}

/// The colors and attributes that captured text leaves on.
///
/// A captured line only says what is different from the line before it.
nonisolated struct TextStyle: Equatable {
  private var attributes: [String] = []
  private var foreground: String?
  private var background: String?
  private var underline: String?

  /// What turns the same on, from nothing.
  var sequence: [UInt8] {
    let codes = attributes + [foreground, background, underline].compactMap(\.self)
    return codes.isEmpty ? [] : Array("\u{1B}[\(codes.joined(separator: ";"))m".utf8)
  }

  /// Leaves out the spaces at the end of a line that ends in this style, if they can't be seen.
  ///
  /// tmux fills up lines with them, and they'd end up in what the user copies.
  func trim(_ line: [UInt8]) -> ArraySlice<UInt8> {
    guard self == Self() else { return line[...] }
    let end = line.lastIndex { $0 != UInt8(ascii: " ") }.map { $0 + 1 } ?? 0
    return line[..<end]
  }

  /// Follows the SGR sequences (`ESC [ … m`) in some text.
  mutating func read(_ text: [UInt8]) {
    var rest = text[...]
    while let escape = rest.firstIndex(of: 0x1B) {
      rest = rest[(escape + 1)...]
      guard rest.first == UInt8(ascii: "[") else { continue }
      let parameters = rest.dropFirst().prefix { (0x30...0x3B).contains($0) }
      rest = rest[parameters.endIndex...]
      if rest.first == UInt8(ascii: "m") { apply(String(decoding: parameters, as: UTF8.self)) }
    }
  }

  private mutating func apply(_ parameters: String) {
    var codes = parameters.split(separator: ";", omittingEmptySubsequences: false)
      .map(String.init)[...]
    /// Takes the rest of a color such as 38;5;n or 38;2;r;g;b.
    func color(_ first: String) -> String {
      let count = codes.first == "5" ? 2 : codes.first == "2" ? 4 : 0
      defer { codes = codes.dropFirst(count) }
      return ([first] + codes.prefix(count)).joined(separator: ";")
    }
    while let code = codes.popFirst() {
      // A color can also come in one piece, as 38:2::r:g:b.
      switch Int(code.prefix { $0 != ":" }) ?? 0 {
      case 0: self = Self()
      case 38: foreground = code == "38" ? color(code) : code
      case 48: background = code == "48" ? color(code) : code
      case 58: underline = code == "58" ? color(code) : code
      case 39: foreground = nil
      case 49: background = nil
      case 59: underline = nil
      case 30...37, 90...97: foreground = code
      case 40...47, 100...107: background = code
      default: if !attributes.contains(code) { attributes.append(code) }
      }
    }
  }
}
