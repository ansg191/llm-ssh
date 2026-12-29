import Foundation
import SwiftData
import SwiftTerm
import Testing

@testable import llm_ssh

@Suite("What tmux prints in control mode")
struct TmuxControlParserTests {
  private static let transcript = """
    %begin 1766900000 270 0\r
    %end 1766900000 270 0\r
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
    %extended-output %0 1500 : late : text
    %subscription-changed program $0 @0 0 %0 : vim : x
    %pause %0
    %continue %0
    %session-changed $1 tern-1
    %exit
    %exit server exited

    lost server

    """.replacingOccurrences(of: "\r\n", with: "\n")

  private static let messages: [TmuxControlParser.Message] = [
    .reply(TmuxControlParser.Reply(isRequested: false, succeeded: true, lines: [])),
    .output(pane: "%0", bytes: Array("a\\b\u{1B}[1mc\r\n d".utf8)),
    .reply(
      TmuxControlParser.Reply(
        isRequested: true,
        succeeded: true,
        lines: [
          "first line", "%end of something else", "%end 1766900000 280 1", "%output %9 not output",
        ].map { Array($0.utf8) }
      )
    ),
    .reply(
      TmuxControlParser.Reply(
        isRequested: true,
        succeeded: false,
        lines: [Array("can't find pane: %5".utf8)]
      )
    ),
    .output(pane: "%0", bytes: Array("late : text".utf8)),
    .value(name: "program", "vim : x"),
    .paused(pane: "%0"),
    .attached,
    .exit(reason: nil),
    .exit(reason: "server exited"),
    .text("lost server"),
  ]

  /// The network may split the bytes anywhere.
  @Test(arguments: [1, 2, 3, 7, 64, 100_000])
  func readsPiecesOfAnySize(size: Int) {
    var parser = TmuxControlParser()
    var messages: [TmuxControlParser.Message] = []
    var rest = Array(Self.transcript.utf8)[...]
    while !rest.isEmpty {
      messages += parser.read(Array(rest.prefix(size)))
      rest = rest.dropFirst(size)
    }
    #expect(messages == Self.messages)
  }

  @Test func keepsBytesThatAreNotText() {
    var parser = TmuxControlParser()
    let bytes: [UInt8] = [0xE2, 0x9D, 0xFF, 0x80]
    #expect(
      parser.read(Array("%output %3 ".utf8) + bytes + Array("\n".utf8))
        == [.output(pane: "%3", bytes: bytes)]
    )
  }

  /// Otherwise a server could fill up the phone's memory.
  @Test(arguments: ["%output %0 ", "%begin 1 1 1\n"])
  func noticesThatALineOrAReplyNeverEnds(start: String) {
    var parser = TmuxControlParser()
    _ = parser.read(Array(start.utf8))
    let isReply = start.hasSuffix("\n")
    let piece = [UInt8](repeating: 0x78, count: 1 << 20) + (isReply ? [0x0A] : [])
    for _ in 0..<16 { _ = parser.read(piece) }
    #expect(parser.isOverflowing)
  }

  @Test(
    arguments: [
      ("\\000\\177\\377", [0, 0x7F, 0xFF]),
      ("\\134033", Array("\\033".utf8)),
      // Not an escape, so it stays as it is.
      ("\\", Array("\\".utf8)),
      ("\\01", Array("\\01".utf8)),
      ("\\018", Array("\\018".utf8)),
      ("\\777", Array("\\777".utf8)),
      ("", []),
    ] as [(String, [UInt8])]
  )
  func undoesEscapes(escaped: String, bytes: [UInt8]) {
    #expect(TmuxControlParser.unescape(Array(escaped.utf8)[...]) == bytes)
  }
}

@Suite("Looking for tmux")
struct TmuxDetectionTests {
  private static let old = TmuxProgram(path: "/usr/bin/tmux", version: "2.7")
  private static let new = TmuxProgram(path: "/opt/tmux/bin/tmux", version: "3.5a")

  @Test(
    arguments: [
      ("3.2", true), ("3.2a", true), ("3.10", true), ("4.0", true), ("next-3.7", true),
      ("openbsd-7.6", true), ("master", true), ("3.1c", false), ("2.9a", false), ("1.8", false),
      ("next-3.1", false),
    ]
  )
  func knowsWhichVersionsWork(version: String, isSupported: Bool) {
    #expect(TmuxProgram(path: "/usr/bin/tmux", version: version).isSupported == isSupported)
  }

  @Test func readsWhatTheCommandPrints() throws {
    let output = """
      Rocky Linux release 9
      TERN_TMUX_FOUND=/usr/bin/tmux
      TERN_TMUX_FOUND_VERSION=tmux 2.7
      TERN_TMUX_CUSTOM=/opt/tmux/bin/tmux
      TERN_TMUX_CUSTOM_VERSION=tmux 3.5a
      TERN_TMUX_DONE=1
      """
    #expect(
      TmuxDetection(output: output, customPath: "/opt/tmux/bin/tmux")
        == TmuxDetection(found: Self.old, customPath: "/opt/tmux/bin/tmux", custom: Self.new)
    )
    // Cut off before the end, so there may be more.
    #expect(TmuxDetection(output: String(output.dropLast(18)), customPath: "") == nil)
    // Something else with that name.
    let other = "TERN_TMUX_FOUND=/bin/tmux\nTERN_TMUX_FOUND_VERSION=\nTERN_TMUX_DONE=1\n"
    #expect(TmuxDetection(output: other, customPath: "") == TmuxDetection())
  }

  /// The two run as one command.
  @Test func leavesTheOSAlone() {
    let tmux =
      "TERN_TMUX_FOUND=/usr/bin/tmux\nTERN_TMUX_FOUND_VERSION=tmux 3.2a\nTERN_TMUX_DONE=1\n"
    #expect(
      OSDetector.parse("Linux 5.14.0\nID=\"rocky\"\nVERSION_ID=\"9.4\"\n" + tmux)
        == OSDetector.Result(family: .rocky, version: "9.4")
    )
    #expect(
      OSDetector.parse("Darwin 27.0.0\n27.0.1\n" + tmux)
        == OSDetector.Result(family: .macOS, version: "27.0.1")
    )
    #expect(OSDetector.parse("Linux 5.10.0\n" + tmux) == nil)
  }

  @Test func judgesByThePathInTheSettings() {
    #expect(TmuxAvailability(nil, customPath: "") == .notChecked)
    #expect(TmuxAvailability(TmuxDetection(), customPath: "") == .missing)
    #expect(
      TmuxAvailability(TmuxDetection(found: Self.new), customPath: "") == .available(Self.new)
    )
    #expect(TmuxAvailability(TmuxDetection(found: Self.old), customPath: "") == .tooOld(Self.old))
    // The path is new, so nobody has looked there yet.
    #expect(TmuxAvailability(TmuxDetection(found: Self.new), customPath: "/x/tmux") == .notChecked)
    let wrong = TmuxDetection(found: Self.new, customPath: "/x/tmux")
    #expect(TmuxAvailability(wrong, customPath: "/x/tmux") == .wrongPath)
    let custom = TmuxDetection(found: Self.old, customPath: "/x/tmux", custom: Self.new)
    #expect(TmuxAvailability(custom, customPath: "/x/tmux") == .available(Self.new))
    // The server didn't get to the end, but may with another path.
    let inconclusive = TmuxDetection(isInconclusive: true)
    #expect(TmuxAvailability(inconclusive, customPath: "") == .unknown)
    #expect(TmuxAvailability(inconclusive, customPath: "/x/tmux") == .notChecked)
    // The path was cleared after the last look.
    #expect(TmuxAvailability(custom, customPath: "") == .tooOld(Self.old))
  }

  @Test(
    arguments: [
      ("TERN_TMUX_DONE=1\n", 0, false, TmuxDetection()),
      // csh complains about the quotes.
      ("Unmatched '''.\n", 1, false, TmuxDetection(isInconclusive: true)),
      ("Pick one:\n", nil, true, TmuxDetection(isInconclusive: true)),
      // The connection ended, which says nothing about the server.
      ("", nil, false, nil),
    ] as [(String, Int?, Bool, TmuxDetection?)]
  )
  func noticesThatASearchDidNotEnd(
    output: String,
    exitStatus: Int?,
    timedOut: Bool,
    detection: TmuxDetection?
  ) {
    let result = SSHExecResult(
      output: output,
      exitStatus: exitStatus,
      truncated: false,
      timedOut: timedOut
    )
    #expect(TmuxDetection(result, customPath: "") == detection)
  }

  @Test(
    arguments: [
      ("idle\n", .shell),
      ("busy\nrsync\n", .program("rsync")),
      ("motd\nbusy\nrsync\n", .program("rsync")),
      ("busy\nidle\n", .program("idle")),
      ("busy\n", .program("")),
      ("", nil),
    ] as [(String, TerminalOccupant?)]
  )
  func readsWhichProgramHasATerminal(output: String, occupant: TerminalOccupant?) {
    #expect(TerminalOccupant(output: output) == occupant)
  }
}

@Suite("Conversation with tmux")
struct TmuxConversationTests {
  /// Answers commands the way tmux does.
  private struct Server {
    private var number = 100

    /// One reply for each command, with these lines.
    mutating func reply(_ replies: [String]..., failing: Bool = false) -> [UInt8] {
      var text = ""
      for (index, lines) in replies.enumerated() {
        number += 1
        let isError = failing && index == replies.count - 1
        text += "%begin 1 \(number) 1\n"
        text += lines.map { $0 + "\n" }.joined()
        text += "\(isError ? "%error" : "%end") 1 \(number) 1\n"
      }
      return Array(text.utf8)
    }
  }

  private var server = Server()
  private var conversation = TmuxConversation(session: "tern-1", columns: 20, rows: 3)

  private static func state(
    columns: Int = 20,
    rows: Int = 3,
    isAlternate: Bool = false,
    history: Int = 0
  ) -> String {
    "%4|\(columns)|\(rows)|\(history)|2|1|\(isAlternate ? 1 : 0)|0|0|1|0|0|0|0|1|0|0|0|0|0|0|"
      + "\(rows - 1)||zsh|box"
  }

  /// The commands on one line, or nil if that isn't what the bytes are.
  private func commands(_ bytes: [UInt8]) -> [String]? {
    let text = String(decoding: bytes, as: UTF8.self)
    guard text.hasSuffix("\n"), text.count(where: \.isNewline) == 1 else { return nil }
    return text.dropLast().components(separatedBy: " ; ")
  }

  private mutating func start(_ start: String) throws {
    let marker = "Welcome!\n\n\(TmuxServer.marker) \(start)\n%begin 1 1 0\n%end 1 1 0\n"
    // Too early: there may be no session yet.
    #expect(conversation.receive(Array(marker.utf8)).isEmpty)
    let setUp = conversation.receive(Array("%session-changed $1 tern-1\n".utf8))
    #expect(try #require(commands(setUp)).count == 2)
    #expect(!conversation.isReady)
  }

  /// Answers the first commands, and returns the next ones.
  private mutating func setUp(_ state: String = Self.state()) -> [UInt8] {
    let next = conversation.receive(server.reply([], [state]))
    let end = (next.firstIndex(of: 0x0A) ?? -1) + 1
    let subscriptions = commands(Array(next[..<end])) ?? []
    #expect(subscriptions.count == 2)
    #expect(subscriptions.allSatisfy { $0.contains(/^refresh-client -B '[a-z]+:%4:/) })
    #expect(conversation.receive(server.reply([], [])).isEmpty)
    return Array(next[end...])
  }

  private mutating func events() -> [ShellEvent] {
    var events: [ShellEvent] = []
    while let event = conversation.nextEvent() { events.append(event) }
    return events
  }

  private func isScreen(_ event: ShellEvent?, showing text: String) -> Bool {
    guard case .screen(let screen)? = event else { return false }
    return String(decoding: screen.output, as: UTF8.self).contains(text)
  }

  @Test mutating func startsANewSession() throws {
    try start("created")
    #expect(conversation.start == .created)
    // The shell may be faster than the answer.
    #expect(conversation.receive(Array("%output %4 $ \n".utf8)).isEmpty)
    #expect(setUp().isEmpty)
    #expect(conversation.isReady)
    #expect(events() == [.output(Array("$ ".utf8))])

    #expect(
      commands(conversation.type(Array("ls\r".utf8)[...])) == ["send-keys -t %4 -H 6c 73 d"]
    )
    // Many small pieces are shown at once, and other panes aren't Tern's.
    let output = "%output %4 a\n%output %5 x\n%output %4 b\n"
    #expect(conversation.receive(Array(output.utf8)).isEmpty)
    #expect(events() == [.output(Array("ab".utf8))])
    #expect(conversation.receive(Array("%exit\n%output %4 c\n".utf8)).isEmpty)
    #expect(events() == [.closed(exitStatus: nil, connectionLost: false)])
    #expect(conversation.type(Array("x".utf8)[...]).isEmpty)
  }

  @Test mutating func bringsBackTheMainScreen() throws {
    try start("attached")
    let request = try #require(commands(setUp()))
    #expect(request.count == 6)
    #expect(request[0] == "resize-window -t %4 -x 20 -y 3")
    // This is on the screen that's coming.
    #expect(conversation.receive(Array("%output %4 early\n".utf8)).isEmpty)
    let screen = server.reply(
      [],
      [],
      [Self.state()],
      ["\\033[3"],
      ["old", "$ "],
      ["old", "$ ", ""]
    )
    // Starts with the end of a character whose start came before the screen.
    let later = Array("%output %4 ".utf8) + [0x94, 0x80] + Array("later ─\n".utf8)
    #expect(conversation.receive(screen + later).isEmpty)
    let events = events()
    #expect(events.count == 2)
    #expect(isScreen(events.first, showing: "old"))
    // The rest of this sequence is in what comes later.
    if case .screen(let screen)? = events.first {
      #expect(screen.output.suffix(3) == [0x1B, 0x5B, 0x33])
      // The terminal has seen nothing of this pane yet.
      #expect(!screen.isRedraw)
    }
    #expect(events.last == .output(Array("later ─".utf8)))
  }

  @Test mutating func bringsBackAFullScreenProgram() throws {
    try start("attached")
    _ = setUp()
    // The first request is for a main screen, and the answer says that it isn't one.
    let state = Self.state(isAlternate: true)
    let request = try #require(
      commands(conversation.receive(server.reply([], [], [state], [], ["~"], ["~"])))
    )
    #expect(request.count == 7)
    #expect(events().isEmpty)
    // There's no history, so what looks like it is a row of the program.
    let screen = server.reply([], [], [state], [], ["VIM"], ["$ vi", "", ""], ["VIM", "~", "~"])
    #expect(conversation.receive(screen).isEmpty)
    let events = events()
    #expect(events.count == 1)
    #expect(isScreen(events.first, showing: "$ vi"))
    guard case .screen(let screen)? = events.first else { return }
    let text = String(decoding: screen.output, as: UTF8.self)
    #expect(text.components(separatedBy: "VIM").count == 2)
  }

  /// tmux only gives the main screen its size once the program has ended.
  @Test mutating func looksAgainWhenAFullScreenProgramEnds() throws {
    func value(_ isAlternate: Int) -> [UInt8] {
      Array("%subscription-changed alternate $1 @1 0 %4 : \(isAlternate)\n".utf8)
    }
    try start("created")
    _ = setUp()
    // As long as the terminal saw everything, it's right as it is.
    #expect(conversation.receive(value(0) + value(1) + value(0)).isEmpty)
    let state = Self.state(columns: 30, isAlternate: true)
    #expect(commands(conversation.resize(columns: 30, rows: 3))?.count == 6)
    #expect(
      commands(conversation.receive(server.reply([], [], [state], [], ["~"], ["~"])))?.count == 7
    )
    _ = conversation.receive(
      server.reply([], [], [state], [], ["VIM"], ["$ vi", "", ""], ["VIM", "~", "~"])
    )
    #expect(events().count == 1)
    #expect(conversation.receive(value(1)).isEmpty)
    #expect(commands(conversation.receive(value(0)))?.count == 6)
    _ = conversation.receive(
      server.reply([], [], [Self.state(columns: 30)], [], ["$ vi"], ["$ vi", "", ""])
    )
    #expect(events().count == 1)
    #expect(conversation.receive(value(1) + value(0)).isEmpty)
  }

  /// tmux wraps long lines its own way, and a screen for the old size is no use.
  @Test mutating func asksForTheScreenWhenTheWidthChanges() throws {
    try start("created")
    _ = setUp()
    // The keyboard only changes the height.
    #expect(
      commands(conversation.resize(columns: 20, rows: 2)) == ["resize-window -t %4 -x 20 -y 2"]
    )
    _ = conversation.receive(server.reply([]))
    #expect(conversation.resize(columns: 20, rows: 2).isEmpty)
    #expect(conversation.resize(columns: 0, rows: 0).isEmpty)
    #expect(commands(conversation.resize(columns: 30, rows: 2))?.count == 6)
    // Turned back before the answer: that one is for the wrong size, so it's asked for again.
    #expect(conversation.resize(columns: 20, rows: 3).isEmpty)
    let old = server.reply([], [], [Self.state(columns: 30, rows: 2)], [], ["a"], ["a", ""])
    let again = try #require(commands(conversation.receive(old)))
    #expect(again.first == "resize-window -t %4 -x 20 -y 3")
    #expect(events().isEmpty)
    let new = server.reply([], [], [Self.state()], [], ["b"], ["b", "", ""])
    #expect(conversation.receive(new).isEmpty)

    // The new screen is on its way to the terminal, or was just handed over.
    #expect(commands(conversation.resize(columns: 20, rows: 2))?.count == 6)
    let shorter = server.reply([], [], [Self.state(rows: 2)], [], ["c"], ["c", ""])
    _ = conversation.receive(shorter)
    let both = [conversation.nextEvent(), conversation.nextEvent()]
    #expect(isScreen(both.last ?? nil, showing: "c"))
    #expect(commands(conversation.resize(columns: 20, rows: 3))?.count == 6)
    _ = conversation.receive(new)
    #expect(events().count == 1)
    // The terminal has shown it by the time it asks for more.
    #expect(commands(conversation.resize(columns: 20, rows: 2))?.count == 1)
  }

  /// tmux may fill new rows with scrollback where SwiftTerm leaves them empty.
  @Test mutating func asksWhereTheCursorIsWhenThereAreMoreRows() throws {
    try start("created")
    _ = setUp()
    let question = "display-message -p -t %4 '#{cursor_y} #{alternate_on}'"
    let request = commands(conversation.resize(columns: 20, rows: 5))
    #expect(request == ["resize-window -t %4 -x 20 -y 5", question])
    _ = conversation.receive(server.reply([], ["2 0"]))
    #expect(events() == [.cursorRow(2)])
    // The answer comes too late for this size, so it's asked again.
    _ = conversation.resize(columns: 20, rows: 6)
    #expect(commands(conversation.resize(columns: 20, rows: 4))?.last == question)
    _ = conversation.receive(server.reply([], ["3 0"]))
    #expect(events().isEmpty)
    _ = conversation.receive(server.reply([], ["1 0"]))
    #expect(events() == [.cursorRow(1)])
    #expect(commands(conversation.resize(columns: 20, rows: 3))?.count == 1)
    _ = conversation.receive(server.reply([]))
    _ = conversation.resize(columns: 20, rows: 4)
    _ = conversation.receive(server.reply([], ["1 0"]))
    #expect(events() == [.cursorRow(1)])

    #expect(commands(conversation.redraw())?.count == 6)
    let state = Self.state(rows: 4)
    _ = conversation.receive(server.reply([], [], [state], [], ["a"], ["a", "", "", ""]))
    guard case .screen(let screen)? = conversation.nextEvent() else {
      Issue.record("There's no screen")
      return
    }
    #expect(screen.isRedraw)
  }

  /// The cursor is the program's then, and says nothing about the main screen.
  @Test mutating func looksAtTheMainScreenOnceAProgramEndsAfterThereWereMoreRows() throws {
    try start("created")
    _ = setUp()
    _ = conversation.resize(columns: 20, rows: 5)
    _ = conversation.receive(server.reply([], ["0 1"]))
    #expect(events() == [.cursorRow(0)])
    let end = Array("%subscription-changed alternate $1 @1 0 %4 : 0\n".utf8)
    #expect(commands(conversation.receive(end))?.count == 6)
  }

  /// Otherwise the terminal would still have the old modes after the redraw.
  @Test mutating func showsWhatComesDuringARedraw() throws {
    try start("created")
    _ = setUp()
    let output = Array("%output %4 \\033[?2004h\n".utf8)
    let mode = ShellEvent.output(Array("\u{1B}[?2004h".utf8))
    #expect(commands(conversation.resize(columns: 30, rows: 3))?.count == 6)
    _ = conversation.receive(output)
    #expect(events() == [mode])
    let screen = server.reply([], [], [Self.state(columns: 30)], [], ["a"], ["a", "", ""])
    _ = conversation.receive(screen)
    #expect(events().count == 1)
    // After a pause something is missing in between, so it has to wait for the screen.
    _ = conversation.receive(Array("%pause %4\n".utf8) + output)
    #expect(events().isEmpty)
  }

  /// Somebody has split the window, and asking again wouldn't change that.
  @Test mutating func takesAScreenOfAnotherSizeIfItHasTo() throws {
    try start("attached")
    _ = setUp()
    let half = server.reply([], [], [Self.state(rows: 1)], [], ["half"], ["half"])
    #expect(conversation.receive(half).isEmpty)
    #expect(isScreen(conversation.nextEvent(), showing: "half"))
  }

  @Test mutating func goesOnAfterAFailure() throws {
    try start("attached")
    _ = setUp()
    #expect(conversation.receive(server.reply(["can't do that"], failing: true)).isEmpty)
    _ = conversation.receive(Array("%output %4 more\n".utf8))
    #expect(events() == [.output(Array("more".utf8))])
    #expect(commands(conversation.resize(columns: 30, rows: 3))?.count == 6)
    let screen = server.reply([], [], [Self.state(columns: 30)], [], ["new"], ["new", "", ""])
    _ = conversation.receive(screen)
    #expect(isScreen(conversation.nextEvent(), showing: "new"))
  }

  @Test mutating func endsWhenAReplyNeverEnds() throws {
    try start("created")
    _ = setUp()
    _ = conversation.receive(Array("%begin 1 900 1\n".utf8))
    let line = [UInt8](repeating: 0x78, count: 1 << 20) + [0x0A]
    for _ in 0..<20 { _ = conversation.receive(line) }
    #expect(events() == [.closed(exitStatus: nil, connectionLost: false)])
  }

  @Test mutating func catchesUpAfterAPause() throws {
    try start("created")
    _ = setUp()
    let request = try #require(commands(conversation.receive(Array("%pause %4\n".utf8))))
    #expect(request.contains("refresh-client -A '%4:continue'"))
    #expect(request.count == 6)
  }

  @Test mutating func showsSignsOfLife() throws {
    conversation = TmuxConversation(session: "tern-1", columns: 20, rows: 3, secondsBetweenSigns: 2)
    #expect(conversation.secondPassed().isEmpty && conversation.secondPassed().isEmpty)
    try start("created")
    _ = setUp()
    var signs: [[String]?] = []
    for _ in 0..<4 {
      let sign = conversation.secondPassed()
      if sign.isEmpty { continue }
      signs.append(commands(sign))
      _ = conversation.receive(server.reply([]))
    }
    #expect(signs == [["set-option -t %4 @tern_alive 1"], ["set-option -t %4 @tern_alive 2"]])
  }

  /// tmux can hold back replies until it hears something.
  @Test mutating func asksOnceForMissingReplies() throws {
    try start("created")
    _ = setUp()
    #expect(conversation.secondPassed().isEmpty)
    // Nothing is missing.
    #expect(conversation.secondPassed().isEmpty)
    _ = conversation.type(Array("x".utf8)[...])
    #expect(!conversation.secondPassed().isEmpty)
    #expect(conversation.secondPassed().isEmpty)
    // Something comes, but not everything.
    _ = conversation.receive(server.reply([]))
    #expect(conversation.secondPassed().isEmpty)
    #expect(!conversation.secondPassed().isEmpty)
    _ = conversation.receive(server.reply([], []))
    #expect(conversation.secondPassed().isEmpty)
    #expect(conversation.secondPassed().isEmpty)
  }

  /// tmux can also hold back that it dropped output, and then the rest never comes.
  @Test mutating func asksOnceAfterOutput() throws {
    try start("created")
    _ = setUp()
    _ = conversation.receive(Array("%output %4 a\n".utf8))
    #expect(conversation.secondPassed().isEmpty)
    #expect(!conversation.secondPassed().isEmpty)
    _ = conversation.receive(server.reply([]))
    for _ in 0..<3 { #expect(conversation.secondPassed().isEmpty) }
  }

  @Test mutating func namesTheProgram() throws {
    try start("created")
    _ = setUp()
    for (value, name) in [("vim", "vim"), ("", nil), ("coreutils", nil)] as [(String, String?)] {
      let line = "%subscription-changed program $1 @1 0 %4 : \(value)\n"
      _ = conversation.receive(Array(line.utf8))
      #expect(conversation.nextEvent() == .program(name))
    }
  }

  @Test mutating func saysWhyThereIsNoSession() throws {
    let text =
      "\n\(TmuxServer.marker) created\n%begin 1 1 0\nno space for a session\n%error 1 1 0\n"
    _ = conversation.receive(Array(text.utf8))
    #expect(conversation.failure == "no space for a session")
    #expect(conversation.failureReason == "no space for a session")
    #expect(!conversation.isReady)
  }

  /// Some reasons come outside of the protocol, before tmux gives up.
  @Test mutating func saysWhyTmuxCanNotStart() throws {
    let text = "Welcome!\n\(TmuxServer.marker) created\n/tmp/tmux-1 has\u{1B}[1m bad permissions\n"
    _ = conversation.receive(Array(text.utf8))
    #expect(conversation.failure == nil)
    #expect(conversation.failureReason == "/tmp/tmux-1 has [1m bad permissions")
  }

  @Test mutating func saysWhyItCanNotBeSetUp() throws {
    try start("created")
    #expect(conversation.receive(server.reply(["unknown flag"], failing: true)).isEmpty)
    #expect(conversation.failure == "unknown flag")
    #expect(!conversation.isReady)
  }

  @Test mutating func sendsLongInputInPieces() throws {
    try start("created")
    _ = setUp()
    let bytes = (0..<1000).map { UInt8(truncatingIfNeeded: $0) }
    let text = String(decoding: conversation.type(bytes[...]), as: UTF8.self)
    var typed: [UInt8] = []
    for line in text.split(separator: "\n") {
      let prefix = "send-keys -t %4 -H "
      #expect(line.hasPrefix(prefix))
      typed += line.dropFirst(prefix.count).split(separator: " ").compactMap {
        UInt8($0, radix: 16)
      }
    }
    #expect(typed == bytes)
  }
}

@Suite("Screens from tmux")
struct TmuxScreenTests {
  private final class Delegate: TerminalDelegate {
    var answers = ""

    func send(source: Terminal, data: ArraySlice<UInt8>) {
      answers += String(decoding: data, as: UTF8.self)
    }
  }

  private let delegate = Delegate()

  private func terminal(columns: Int = 10, rows: Int = 4) -> Terminal {
    Terminal(delegate: delegate, options: TerminalOptions(cols: columns, rows: rows))
  }

  /// Every row, with the scrollback, and without spaces at the end.
  private func allRows(_ terminal: Terminal) -> [String] {
    String(decoding: terminal.getBufferAsData(), as: UTF8.self).components(separatedBy: "\n")
      .dropLast().map {
        $0.replacingOccurrences(of: "\0", with: " ").replacing(/\s+$/, with: "")
      }
  }

  /// The rows of the screen that is showing.
  private func rows(_ terminal: Terminal) -> [String] {
    allRows(terminal).suffix(terminal.rows)
  }

  private func bytes(_ lines: [String]) -> [[UInt8]] { lines.map { Array($0.utf8) } }

  private func state(cursor: (Int, Int), isAlternate: Bool = false) -> TmuxScreen.State {
    var state = TmuxScreen.State()
    (state.columns, state.rows, state.scrollBottom) = (10, 4, 3)
    (state.cursorX, state.cursorY) = cursor
    state.isAlternate = isAlternate
    return state
  }

  /// Leaves a terminal the way a program that was cut off might have.
  private func messUp(_ terminal: Terminal) {
    terminal.feed(
      text: "junk\r\n\u{1B}[41m\u{1B}[?1049h\u{1B}[2;3rfull\u{1B}[?1h\u{1B}[?1003;1006;1004;2004h"
        + "\u{1B}[?25l\u{1B}[?7l\u{1B}[4h\u{1B})0\u{E}\u{1B}[38;5"
    )
  }

  @Test func showsAPromptWithItsScrollback() {
    let terminal = terminal()
    messUp(terminal)
    let screen = TmuxScreen(
      state: state(cursor: (2, 3)),
      lines: bytes(["one", "two", "a long line of text", "four", "$"]),
      visibleRows: bytes(["a long lin", "e of text ", "four", "$ "])
    )
    terminal.feed(byteArray: screen.output)
    #expect(allRows(terminal) == ["one", "two", "a long lin", "e of text", "four", "$"])
    #expect(rows(terminal) == ["a long lin", "e of text", "four", "$"])
    #expect(terminal.getCursorLocation() == (2, 3))
    #expect(!terminal.isCurrentBufferAlternate)
    #expect(!terminal.applicationCursor)
    #expect(!terminal.bracketedPasteMode)
    #expect(terminal.mouseMode == .off)
    // Typing goes on as usual, in plain colors and with wrapping.
    terminal.feed(text: "echo hello")
    #expect(allRows(terminal).suffix(2) == ["$ echo hel", "lo"])
    let cell = terminal.getCharData(col: 0, row: 3)
    #expect(cell?.attribute.fg == .defaultColor && cell?.attribute.bg == .defaultColor)
  }

  @Test func putsAShortScreenAtTheTop() {
    let terminal = terminal()
    let screen = TmuxScreen(
      state: state(cursor: (2, 1)),
      lines: bytes(["hi", "$", "", ""]),
      visibleRows: bytes(["hi", "$ ", "", ""])
    )
    terminal.feed(byteArray: screen.output)
    #expect(rows(terminal) == ["hi", "$", "", ""])
    #expect(allRows(terminal).count == 4)
    #expect(terminal.getCursorLocation() == (2, 1))
  }

  /// Leaving the program shows the prompt it was started from.
  @Test func showsAFullScreenProgramOverTheMainScreen() {
    let terminal = terminal()
    messUp(terminal)
    var state = state(cursor: (1, 2), isAlternate: true)
    (state.savedX, state.savedY) = (4, 3)
    state.hasApplicationCursorKeys = true
    state.mouseModes = [1002, 1006]
    state.showsCursor = false
    (state.scrollTop, state.scrollBottom) = (0, 2)
    let screen = TmuxScreen(
      state: state,
      lines: bytes(["old", "one", "two", "three", "$ vi"]),
      savedRowCount: 4,
      visibleRows: bytes(["text", "~", "~", "\u{1B}[7mstatus    "])
    )
    terminal.feed(byteArray: screen.output)
    #expect(terminal.isCurrentBufferAlternate)
    #expect(rows(terminal) == ["text", "~", "~", "status"])
    #expect(terminal.getCursorLocation() == (1, 2))
    #expect(terminal.applicationCursor)
    #expect(terminal.mouseMode == .buttonEventTracking)
    // Scrolls between the top and the status line only.
    terminal.feed(text: "\u{1B}[3;1H\nnew")
    #expect(rows(terminal) == ["~", "~", "new", "status"])

    terminal.feed(text: "\u{1B}[r\u{1B}[?1049l")
    #expect(!terminal.isCurrentBufferAlternate)
    #expect(allRows(terminal) == ["old", "one", "two", "three", "$ vi"])
    #expect(terminal.getCursorLocation() == (4, 3))
  }

  /// tmux leaves the cursor past the last column until the next character comes.
  @Test func wrapsAfterAFullRow() {
    let terminal = terminal()
    let screen = TmuxScreen(
      state: state(cursor: (10, 0)),
      lines: bytes(["0123456789", "", "", ""]),
      visibleRows: bytes(["0123456789", "", "", ""])
    )
    terminal.feed(byteArray: screen.output)
    terminal.feed(text: "x")
    #expect(rows(terminal) == ["0123456789", "x", "", ""])
  }

  /// Copied text would have the spaces, and only the one after a prompt means something.
  @Test func leavesOutPaddingAtTheEndOfLines() {
    let terminal = terminal()
    let rows = ["ab        ", "\u{1B}[41m  ", "\u{1B}[49mc   ", "$         "]
    let screen = TmuxScreen(
      state: state(cursor: (2, 3)),
      lines: bytes(["old       "] + rows),
      visibleRows: bytes(rows)
    )
    terminal.feed(byteArray: screen.output)
    let text = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
    let ends = text.components(separatedBy: "\n").map {
      $0.replacing(/\0+$/, with: "")
    }
    #expect(ends.prefix(4) == ["old", "ab", "  ", "c"])
    #expect(ends[4].hasPrefix("$ "))
  }

  /// A program may have written them past the edge, and they were a row of their own.
  @Test func keepsPaddingThatFillsARow() {
    let terminal = terminal()
    let screen = TmuxScreen(
      state: state(cursor: (0, 1)),
      lines: bytes(["x            ", "\u{1B}[1my\u{1B}[0m         ", "", "", ""]),
      visibleRows: bytes(["y         ", "", "", ""])
    )
    terminal.feed(byteArray: screen.output)
    #expect(allRows(terminal) == ["x", "", "y", "", "", ""])
  }

  /// The two were captured on their own, so the colors of one don't go on in the other.
  @Test func startsTheSavedScreenInPlainColors() throws {
    let terminal = terminal()
    let screen = TmuxScreen(
      state: state(cursor: (0, 0), isAlternate: true),
      lines: bytes(["\u{1B}[31mred", "plain", "", "", ""]),
      savedRowCount: 4,
      visibleRows: bytes(["", "", "", ""])
    )
    terminal.feed(byteArray: screen.output)
    terminal.feed(text: "\u{1B}[?1049l")
    let row = { try #require(terminal.getScrollInvariantLine(row: $0)?[0]).attribute.fg }
    #expect(try row(0) == .ansi256(code: 1))
    #expect(try row(1) == .defaultColor)
  }

  /// When only the size changes, the terminal still knows what tmux can't tell.
  @Test(arguments: [false, true])
  func keepsWhatOnlyTheTerminalKnows(isRedraw: Bool) {
    let terminal = terminal()
    terminal.feed(text: "\u{1B}[?1004h\u{1B}[=1u")
    var screen = TmuxScreen(
      state: state(cursor: (0, 0)),
      lines: bytes(["", "", "", ""]),
      visibleRows: bytes(["", "", "", ""])
    )
    screen.isRedraw = isRedraw
    screen.keyboardFlags = isRedraw ? terminal.keyboardEnhancementFlags.rawValue : 0
    terminal.feed(byteArray: screen.output)
    // Asks whether it reports focus.
    delegate.answers = ""
    terminal.feed(text: "\u{1B}[?1004$p")
    #expect(delegate.answers == "\u{1B}[?1004;\(isRedraw ? 1 : 2)$y")
    #expect(terminal.keyboardEnhancementFlags.rawValue == (isRedraw ? 1 : 0))
  }

  /// tmux says a color once, and it may go on for many lines.
  @Test func carriesColorsFromLineToLine() throws {
    let terminal = terminal()
    let red = "\u{1B}[31mred"
    let screen = TmuxScreen(
      state: state(cursor: (0, 3)),
      lines: bytes(["up \(red)", "more", "still", "\u{1B}[39mplain", ""]),
      visibleRows: bytes(["\u{1B}[31mmore", "still", "\u{1B}[39mplain", ""])
    )
    terminal.feed(byteArray: screen.output)
    let row = { (row: Int) in
      try #require(terminal.getScrollInvariantLine(row: row)?[0]).attribute.fg
    }
    #expect(try row(1) == .ansi256(code: 1))
    #expect(try row(2) == .ansi256(code: 1))
    #expect(try row(3) == .defaultColor)
  }

  @Test func drawsLinesFromTheOtherCharacterSet() {
    let terminal = terminal()
    let rows = ["\u{E}lqk\u{F}lqk", "", "", ""]
    let screen = TmuxScreen(
      state: state(cursor: (0, 1)),
      lines: bytes(rows),
      visibleRows: bytes(rows)
    )
    terminal.feed(byteArray: screen.output)
    #expect(self.rows(terminal)[0] == "┌─┐lqk")
  }

  @Test func readsTheStateOfAPane() throws {
    let line = "%12|80|24|7|3|9|1|2|22|0|1|1|1|1|0|0|1|0|0|1|1|20|1|vim|a | title"
    let state = try #require(TmuxScreen.State(Array(line.utf8)))
    #expect(state.pane == "%12")
    #expect((state.columns, state.rows, state.historySize) == (80, 24, 7))
    #expect((state.cursorX, state.cursorY) == (3, 9))
    #expect((state.savedX, state.savedY) == (2, 22))
    #expect(state.isAlternate && !state.showsCursor && state.inserts && !state.wraps)
    #expect(state.mouseModes == [1002, 1006])
    #expect((state.scrollTop, state.scrollBottom) == (1, 20))
    #expect(state.pastesInBrackets)
    #expect(state.title == "a | title")
    #expect(TmuxScreen.State(Array("can't find pane".utf8)) == nil)
    // Nobody has such a terminal, but it mustn't crash the app.
    let huge = line.replacingOccurrences(of: "|1|20|", with: "|\(Int.max)|\(Int.max)|")
      .replacingOccurrences(of: "|2|22|", with: "|\(Int.max)|\(Int.max)|")
    let hugeState = try #require(TmuxScreen.State(Array(huge.utf8)))
    #expect(hugeState.scrollTop > 1000 && hugeState.savedY > 1000)
    #expect(!TmuxScreen(state: hugeState, lines: [[]], visibleRows: []).output.isEmpty)
    // As many as there are in the format.
    #expect(TmuxScreen.State.format.components(separatedBy: "|").count == 25)
  }

  /// Only tmux 3.7 and later say whether a program wants its pastes in brackets.
  @Test(arguments: [("zsh", true), ("vim", true), ("python3", false), ("cat", false)])
  func guessesAboutPastes(program: String, isBracketed: Bool) throws {
    let line = "%1|80|24|0|0|0|0|0|0|1|0|0|0|0|1|0|0|0|0|0|0|23||\(program)|"
    #expect(try #require(TmuxScreen.State(Array(line.utf8))).pastesInBrackets == isBracketed)
  }

  @Test(
    arguments: [
      ("plain", ""),
      ("\u{1B}[1;31mx", "\u{1B}[1;31m"),
      ("\u{1B}[1;31mx\u{1B}[0m", ""),
      ("\u{1B}[1mx\u{1B}[m", ""),
      ("\u{1B}[38;5;200;48;2;1;2;3mx", "\u{1B}[38;5;200;48;2;1;2;3m"),
      ("\u{1B}[38;5;1mx\u{1B}[39;4m", "\u{1B}[4m"),
      ("\u{1B}[97;101mx\u{1B}[49m", "\u{1B}[97m"),
      ("\u{1B}[4:3;58:5:9mx", "\u{1B}[4:3;58:5:9m"),
      // Not about text: this one moves the cursor.
      ("\u{1B}[31Hx", ""),
      ("\u{1B}[31", ""),
    ]
  )
  func followsTextStyles(text: String, sequence: String) {
    var style = TextStyle()
    style.read(Array(text.utf8))
    #expect(String(decoding: style.sequence, as: UTF8.self) == sequence)
  }
}

@Suite("Tabs that keep running")
struct PersistentTabsTests {
  private static let tmux = TmuxProgram(path: "/usr/bin/tmux", version: "3.2a")
  private static let old = TmuxProgram(path: "/usr/bin/tmux", version: "2.7")

  /// Tabs that run at an address, where Tern has looked for them.
  private static func tabs(_ sessions: [String], at address: String) -> KeptTabs {
    var tabs = KeptTabs()
    tabs.arrive(at: address, finding: [])
    for session in sessions {
      tabs.add(session, at: address)
      tabs.markStarted(session)
    }
    return tabs
  }

  @Test func countsOnlySessionsThatWereThere() {
    var tabs = KeptTabs()
    for session in ["a", "b", "a"] { tabs.add(session, at: "ops@box") }
    #expect(tabs.sessions(at: "ops@box") == ["a", "b"])
    #expect(tabs.count == 0)
    tabs.markStarted("b")
    #expect(tabs.count == 1 && tabs.count(at: "ops@box") == 1 && tabs.count(at: "ops@new") == 0)
    #expect(tabs.hasStarted("b") && !tabs.hasStarted("a"))
    // Both may be on the server, so both have to be ended.
    for session in ["a", "b", "b"] { tabs.close(session, at: "ops@box") }
    #expect(tabs.open.isEmpty)
    #expect(tabs.closed.map(\.session) == ["a", "b"])
    #expect(!tabs.isEmpty)
  }

  /// The same server may have a new name.
  @Test func followsSessionsToANewAddress() {
    var tabs = Self.tabs(["a", "b", "c"], at: "ops@old")
    tabs.close("c", at: "ops@old")
    // One of them has ended by itself meanwhile, but Tern can't know that.
    tabs.arrive(at: "ops@new", finding: ["a", "c", "somebody else's"])
    #expect(tabs.sessions(at: "ops@new") == ["a"])
    #expect(tabs.sessions(at: "ops@old") == ["b"])
    #expect(tabs.closed.map(\.address) == ["ops@new"])
    // Back at the old name, it's clear.
    tabs.arrive(at: "ops@old", finding: ["a"])
    #expect(tabs.open == [KeptTabs.Tab(session: "a", address: "ops@old", hasStarted: true)])
    #expect(tabs.closed.map(\.address) == ["ops@new"])
  }

  /// Another server has none of the tabs, and they may well run on where they are.
  @Test func leavesSessionsWhereTheyAre() {
    var tabs = Self.tabs(["a", "b"], at: "ops@one")
    tabs.arrive(at: "ops@two", finding: [])
    #expect(tabs.address == "ops@two")
    #expect(tabs.sessions(at: "ops@two").isEmpty && tabs.count(at: "ops@one") == 2)
    tabs.add("c", at: "ops@two")
    tabs.markStarted("c")
    #expect(tabs.countsByAddress.map(\.address) == ["ops@one", "ops@two"])
    #expect(tabs.countsByAddress.map(\.count) == [2, 1])

    // What is closed at one doesn't come back at the other.
    tabs.arrive(at: "ops@one", finding: ["a", "b"])
    tabs.close("a", at: "ops@one")
    tabs.remove("b")
    #expect(tabs.sessions(at: "ops@one").isEmpty)
    #expect(tabs.sessions(at: "ops@two") == ["c"])
    tabs.arrive(at: "ops@three", finding: [])
    #expect(tabs.sessions(at: "ops@three").isEmpty)

    tabs.forgetTabs(at: ["ops@one"])
    #expect(tabs.open.map(\.session) == ["c"] && tabs.closed.isEmpty)
  }

  @Test func endsSessionsWhereverTheyAre() {
    var tabs = Self.tabs(["a", "b"], at: "ops@old")
    for session in ["a", "b"] { tabs.close(session, at: "ops@new") }
    let told = tabs.closed.map(\.session)
    // It was forgotten once, and turned up after all.
    tabs.close("c", at: "ops@new")
    // One was there, one may be elsewhere, and one wasn't told to end.
    tabs.forget(told, ended: ["a"], at: "ops@new")
    #expect(tabs.closed.map(\.session) == ["b", "c"])
    tabs.forget(["b", "c"], ended: [], at: "ops@new")
    #expect(tabs.closed.map(\.session) == ["b"])
    tabs.forget(["b"], ended: [], at: "ops@old")
    #expect(tabs.isEmpty)
  }

  @Test func remembersTabsWithTheHost() throws {
    let container = try ModelContainer(
      for: Schema(AppSchema.models),
      configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let context = ModelContext(container)
    let host = HostRecord(name: "box", hostname: "box.example.com", user: "ops")
    context.insert(host)
    #expect(host.persistentSessions)
    #expect(host.tmux == .notChecked)
    #expect(host.keptTabs.isEmpty)

    host.tmuxDetection = TmuxDetection(found: Self.tmux)
    host.keptTabs.add("tern-1", at: host.address)
    host.keptTabs.markStarted("tern-1")
    try context.save()
    let saved = try #require(
      try ModelContext(container).fetch(FetchDescriptor<HostRecord>()).first
    )
    #expect(saved.tmux == .available(Self.tmux))
    #expect(saved.keptTabs == host.keptTabs)
    #expect(KeptTabsText.deletion(of: saved).hasSuffix("Your tab keeps running on the server."))
    host.tmuxDetection = nil
    #expect(host.tmux == .notChecked)
  }

  @Test(
    arguments: [
      (0, 2, nil),
      (1, 1, "Your tab keeps running"),
      (2, 2, "Your 2 tabs keep running"),
      (1, 3, "1 of your 3 tabs keeps running"),
      (2, 3, "2 of your 3 tabs keep running"),
      // Nobody has opened them yet.
      (2, 0, "Your 2 tabs keep running"),
    ] as [(Int, Int, String?)]
  )
  func saysHowManyKeepRunning(kept: Int, total: Int, text: String?) {
    #expect(KeptTabsText.keepRunning(kept: kept, of: total) == text)
  }

  @Test func saysWhatCameBack() {
    #expect(
      KeptTabsText.reconnected(kept: 2, of: 2) == "Reconnected. Your 2 tabs kept running."
    )
    #expect(KeptTabsText.reconnected(kept: 0, of: 2) == nil)
  }

  @Test(
    arguments: [
      (0, 1, "It broke"),
      (1, 1, "It broke. Your tab keeps running on web-01."),
    ]
  )
  func saysWhatALossLeaves(kept: Int, total: Int, text: String) {
    #expect(KeptTabsText.lost("It broke", kept: kept, of: total, on: "web-01") == text)
    let sentence = KeptTabsText.lost("It broke.", kept: kept, of: total, on: "web-01")
    #expect(sentence == (kept == 0 ? "It broke." : text))
  }

  @Test(
    arguments: [
      (.program("rsync"), true, "rsync is still running on web-01. Closing the tab ends it."),
      (.program(""), true, "A program is still running on web-01. Closing the tab ends it."),
      (
        nil, true, "Something may still be running in it on web-01. Closing the tab ends it."
      ),
      (
        .program("rsync"), false,
        "rsync was running on web-01. If you close the tab, Tern ends it at the next chance."
      ),
    ] as [(TerminalOccupant?, Bool, String)]
  )
  func asksBeforeClosing(occupant: TerminalOccupant?, isInReach: Bool, text: String) {
    #expect(KeptTabsText.closing(occupant, on: "web-01", isInReach: isInReach) == text)
  }

  private func notes(
    _ tmux: TmuxAvailability,
    isOn: Bool = true,
    customPath: String = "",
    foundPath: String? = nil,
    keptTabs: Int = 0
  ) -> [PersistenceNote] {
    PersistenceNote.notes(
      isOn: isOn,
      tmux: tmux,
      customPath: customPath,
      foundPath: foundPath,
      host: "web-01",
      keptTabs: keptTabs
    )
  }

  @Test func explainsTheSetting() {
    #expect(notes(.notChecked).count == 1)
    #expect(notes(.available(Self.tmux)).map(\.tone) == [.plain, .plain])
    #expect(
      notes(.available(Self.tmux), customPath: "/opt/tmux", foundPath: "/usr/bin/tmux") == [
        PersistenceNote(text: "Found tmux 3.2a.", tone: .good),
        PersistenceNote(text: "Clear the path to go back to /usr/bin/tmux."),
      ]
    )
    #expect(
      notes(.wrongPath, customPath: "/opt/tmux/tmux") == [
        PersistenceNote(text: "There's no tmux at /opt/tmux/tmux.", tone: .bad),
        PersistenceNote(
          text: "Until you fix the path, tabs end when the connection does."
        ),
      ]
    )
    #expect(notes(.missing)[0].text.hasPrefix("web-01 doesn't have tmux, so tabs end"))
    #expect(notes(.tooOld(Self.old))[0].text.hasPrefix("web-01 has tmux 2.7, and Tern needs 3.2"))
    let moved = PersistenceNote.notes(
      isOn: false,
      tmux: .available(Self.tmux),
      customPath: "",
      foundPath: nil,
      host: "web-01",
      keptTabs: 1,
      elsewhere: [("ops@old", 2), ("ops@older", 1)]
    )
    #expect(
      moved.map(\.text) == [
        "New tabs end when the connection does. The tab already running on web-01 stays until you "
          + "close it.",
        "Your 2 tabs keep running at ops@old.",
        "Your tab keeps running at ops@older.",
      ]
    )
    #expect(notes(.unknown)[0].text.hasPrefix("Tern couldn't look for tmux on web-01, so tabs"))
    // The switch can't be used then, so this is what counts.
    #expect(notes(.missing, isOn: false) == notes(.missing))
  }

  @Test(
    arguments: [
      (0, "New tabs end when the connection does."),
      (
        1,
        "New tabs end when the connection does. The tab already running on web-01 stays until you "
          + "close it."
      ),
      (
        2,
        "New tabs end when the connection does. The 2 tabs already running on web-01 stay until "
          + "you close them."
      ),
    ]
  )
  func explainsWhatSwitchingItOffDoes(keptTabs: Int, text: String) {
    let notes = notes(.available(Self.tmux), isOn: false, keptTabs: keptTabs)
    #expect(notes == [PersistenceNote(text: text)])
  }

  @Test func reportsWhatATestFound() {
    let settings = HostTester.Settings(
      name: "web-01",
      hostname: "web-01.example.com",
      port: 22,
      user: "ops",
      proxyJump: "",
      identity: nil
    )
    func report(_ os: OSDetector.Result?, _ tmux: TmuxDetection?) -> String {
      HostTester.report(HostTester.Findings(os: os, tmux: tmux), settings: settings)
    }
    let rocky = OSDetector.Result(family: .rocky, version: "9")
    #expect(
      report(rocky, TmuxDetection(found: Self.tmux))
        == "Connected as ops. Found Rocky 9 and tmux 3.2a."
    )
    #expect(report(rocky, TmuxDetection()) == "Connected as ops. Found Rocky 9.")
    // Too old to use, which the settings below explain.
    #expect(report(rocky, TmuxDetection(found: Self.old)) == "Connected as ops. Found Rocky 9.")
    #expect(
      report(nil, TmuxDetection(found: Self.tmux))
        == "Connected as ops. Couldn't tell which OS it runs. Found tmux 3.2a."
    )
  }
}
