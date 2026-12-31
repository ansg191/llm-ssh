import Foundation
import SwiftData
import SwiftTerm
import Testing

@testable import llm_ssh

@Suite("Looking for tmux")
struct TmuxDetectionTests {
  private static let old = TmuxProgram(path: "/usr/bin/tmux", version: "2.7")
  private static let new = TmuxProgram(path: "/opt/tmux/bin/tmux", version: "3.5a")

  @Test(
    arguments: [
      ("3.2", true),
      ("3.2a", true),
      ("3.10", true),
      ("4.0", true),
      ("next-3.7", true),
      ("openbsd-7.6", true),
      ("master", true),
      ("3.1c", false),
      ("2.9a", false),
      ("1.8", false),
      ("next-3.1", false),
    ]
  )
  func knowsWhichVersionsWork(version: String, isSupported: Bool) {
    #expect(TmuxProgram(path: "/usr/bin/tmux", version: version).isSupported == isSupported)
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
}

/// What rust/src/tmux/screen.rs prints for a screen, on the terminal that has to show it.
///
/// A test over there writes TmuxScreens.json, and says what tmux had for each of the screens.
@Suite("Screens from tmux")
struct TmuxScreenTests {
  private final class Delegate: TerminalDelegate {
    var answers = ""
    var title = ""

    func send(source: Terminal, data: ArraySlice<UInt8>) {
      answers += String(decoding: data, as: UTF8.self)
    }

    func setTerminalTitle(source: Terminal, title: String) {
      self.title = title
    }
  }

  private let delegate = Delegate()
  private let terminal: Terminal
  private let screens: [String: String]

  init() throws {
    terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 10, rows: 4))
    let url = try #require(
      Bundle(for: Delegate.self).url(forResource: "TmuxScreens", withExtension: "json")
    )
    screens = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
  }

  private func screen(_ name: String) throws -> [UInt8] {
    Array(try #require(screens[name]).utf8)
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

  /// The color of the first character in a row, counted from the start of the scrollback.
  ///
  /// - Throws: An `ExpectationFailedError` if there's no such row.
  private func color(ofRow row: Int, in terminal: Terminal) throws -> Attribute.Color {
    try #require(terminal.getScrollInvariantLine(row: row)?[0]).attribute.fg
  }

  /// Leaves the terminal the way a program that was cut off might have.
  private func messUp() {
    terminal.feed(
      text: "junk\r\n\u{1B}[41m\u{1B}[?1049h\u{1B}[2;3rfull\u{1B}[?1h\u{1B}[?1003;1006;1004;2004h"
        + "\u{1B}[?25l\u{1B}[?7l\u{1B}[4h\u{1B})0\u{E}\u{1B}[38;5"
    )
  }

  @Test func showsAPromptWithItsScrollback() throws {
    messUp()
    terminal.feed(byteArray: try screen("prompt with scrollback"))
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

  @Test func putsAShortScreenAtTheTop() throws {
    terminal.feed(byteArray: try screen("short screen"))
    #expect(rows(terminal) == ["hi", "$", "", ""])
    #expect(allRows(terminal).count == 4)
    #expect(terminal.getCursorLocation() == (2, 1))
  }

  /// Leaving the program shows the prompt it was started from.
  @Test func showsAFullScreenProgramOverTheMainScreen() throws {
    messUp()
    terminal.feed(byteArray: try screen("full-screen program"))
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
  @Test func wrapsAfterAFullRow() throws {
    terminal.feed(byteArray: try screen("full row"))
    terminal.feed(text: "x")
    #expect(rows(terminal) == ["0123456789", "x", "", ""])
  }

  /// Copied text would have the spaces, and only the one after a prompt means something.
  @Test func leavesOutPaddingAtTheEndOfLines() throws {
    terminal.feed(byteArray: try screen("padding"))
    let text = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
    let ends = text.components(separatedBy: "\n").map {
      $0.replacing(/\0+$/, with: "")
    }
    #expect(ends.prefix(4) == ["old", "ab", "  ", "c"])
    #expect(ends[4].hasPrefix("$ "))
  }

  /// A program may have written them past the edge, and they were a row of their own.
  @Test func keepsPaddingThatFillsARow() throws {
    terminal.feed(byteArray: try screen("padding that fills a row"))
    #expect(allRows(terminal) == ["x", "", "y", "", "", ""])
  }

  /// The two were captured on their own, so the colors of one don't go on in the other.
  @Test func startsTheSavedScreenInPlainColors() throws {
    terminal.feed(byteArray: try screen("colored scrollback"))
    terminal.feed(text: "\u{1B}[?1049l")
    #expect(try color(ofRow: 0, in: terminal) == .ansi256(code: 1))
    #expect(try color(ofRow: 1, in: terminal) == .defaultColor)
  }

  /// tmux says a color once, and it may go on for many lines.
  @Test func carriesColorsFromLineToLine() throws {
    terminal.feed(byteArray: try screen("color over many lines"))
    #expect(try color(ofRow: 1, in: terminal) == .ansi256(code: 1))
    #expect(try color(ofRow: 2, in: terminal) == .ansi256(code: 1))
    #expect(try color(ofRow: 3, in: terminal) == .defaultColor)
  }

  @Test func drawsLinesFromTheOtherCharacterSet() throws {
    terminal.feed(byteArray: try screen("line drawing"))
    #expect(rows(terminal)[0] == "┌─┐lqk")
  }

  @Test func setsTheModesOfTheProgram() throws {
    terminal.feed(byteArray: try screen("modes"))
    #expect(delegate.title == "a | title")
    #expect(terminal.bracketedPasteMode)
    #expect(terminal.getCursorLocation() == (1, 1))
    // Pushes the rest of the row to the right. The first row is then the first that scrolls.
    terminal.feed(text: "X\u{1B}[1;1HO")
    #expect(rows(terminal) == ["one", "OtXwo", "three", "four"])
    // Asks whether the keypad is in application mode.
    delegate.answers = ""
    terminal.feed(text: "\u{1B}[?66$p")
    #expect(delegate.answers == "\u{1B}[?66;1$y")
  }

  @Test(arguments: [("empty", false), ("empty, redrawn", true)])
  func keepsFocusReportingInARedraw(name: String, isKept: Bool) throws {
    terminal.feed(text: "\u{1B}[?1004h")
    terminal.feed(byteArray: try screen(name))
    // Asks whether it reports focus.
    delegate.answers = ""
    terminal.feed(text: "\u{1B}[?1004$p")
    #expect(delegate.answers == "\u{1B}[?1004;\(isKept ? 1 : 2)$y")
  }

  /// A tab keeps its text when it gets another limit, as far as that fits.
  @Test func changesHowMuchATabKeeps() {
    let tab = ShellTab(title: "box")
    let terminal = tab.terminalView.getTerminal()
    terminal.resize(cols: 10, rows: 4)
    func print(_ numbers: ClosedRange<Int>) {
      tab.receive(Array(numbers.map { "\r\n\($0)" }.joined().utf8))
    }
    func numbers() -> [Int] { allRows(terminal).compactMap { Int($0) } }
    #expect(tab.scrollbackLines == 500)
    print(1...600)
    #expect(numbers() == Array(97...600))
    tab.scrollbackLines = 2000
    #expect(numbers() == Array(97...600))
    print(601...3000)
    #expect(numbers() == Array(997...3000))
    tab.scrollbackLines = 500
    #expect(numbers() == Array(2497...3000))
    print(3001...3001)
    #expect(numbers() == Array(2498...3001))
    // A reset of the terminal, which every screen from tmux starts with.
    tab.scrollbackLines = 1000
    tab.receive(Array("\u{1B}c".utf8))
    print(1...2000)
    #expect(numbers() == Array(997...2000))
  }

  /// When only the size changes, the terminal still knows what tmux can't tell.
  @Test(arguments: [("full row", false), ("full row, redrawn", true)])
  func putsAScreenInATab(name: String, isRedraw: Bool) throws {
    let tab = ShellTab(title: "box")
    let terminal = tab.terminalView.getTerminal()
    terminal.resize(cols: 10, rows: 4)
    terminal.feed(text: "old\u{1B}[?2004h\u{1B}[=1u")
    tab.show(try screen(name), unfinished: Array("\u{1B}[3".utf8), isRedraw: isRedraw)
    #expect(terminal.bracketedPasteMode == isRedraw)
    #expect(terminal.keyboardEnhancementFlags.rawValue == (isRedraw ? 1 : 0))
    // The rest of the color, and then a character that belongs in the next row.
    tab.receive(Array("1mx".utf8))
    #expect(rows(terminal) == ["0123456789", "x", "", ""])
    #expect(try color(ofRow: 0, in: terminal) == .defaultColor)
    #expect(try color(ofRow: 1, in: terminal) == .ansi256(code: 1))
  }
}

@Suite("Tabs that keep running")
struct PersistentTabsTests {
  private static let tmux = TmuxProgram(path: "/usr/bin/tmux", version: "3.2a")
  private static let old = TmuxProgram(path: "/usr/bin/tmux", version: "2.7")

  /// Tabs that run at an address, where Tern has looked for them.
  ///
  /// - Parameters:
  ///   - sessions: The names of their sessions.
  ///   - address: Where they run.
  /// - Returns: The tabs, in the order of the names.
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
    #expect(host.usesPersistentSessions)
    #expect(host.tmux == .notChecked)
    #expect(host.keptTabs.isEmpty)

    host.tmuxDetection = TmuxDetection(found: Self.tmux)
    host.keptTabs.add("tern-1", at: host.address)
    host.keptTabs.markStarted("tern-1")
    try context.save()
    let saved = try #require(try ModelContext(container).fetch(FetchDescriptor<HostRecord>()).first)
    #expect(saved.tmux == .available(Self.tmux))
    #expect(saved.keptTabs == host.keptTabs)
    #expect(KeptTabsText.deletion(of: saved).hasSuffix("Your tab keeps running on the server."))
    let agent = AgentSessionRecord(agent: CodingAgent(id: "fx", name: "fx", command: "fx acp"))
    saved.modelContext?.insert(agent)
    agent.host = saved
    #expect(!KeptTabsText.deletion(of: saved).contains("coding agent"))
    agent.holderID = "a"
    agent.isKept = true
    #expect(KeptTabsText.deletion(of: saved).contains("A coding agent keeps running there."))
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
    #expect(KeptTabsText.running(kept: kept, of: total) == text)
  }

  @Test func saysWhatCameBack() {
    #expect(KeptTabsText.reconnected(kept: 2, of: 2) == "Reconnected. Your 2 tabs kept running.")
    #expect(KeptTabsText.reconnected(kept: 0, of: 2) == nil)
  }

  @Test(arguments: [(0, 1, "It broke"), (1, 1, "It broke. Your tab keeps running on web-01.")])
  func saysWhatALossLeaves(kept: Int, total: Int, text: String) {
    #expect(KeptTabsText.lost("It broke", kept: kept, of: total, on: "web-01") == text)
    let sentence = KeptTabsText.lost("It broke.", kept: kept, of: total, on: "web-01")
    #expect(sentence == (kept == 0 ? "It broke." : text))
  }

  @Test(
    arguments: [
      (.program("rsync"), true, "rsync is still running on web-01. Closing the tab ends it."),
      (.program(nil), true, "A program is still running on web-01. Closing the tab ends it."),
      (nil, true, "Something may still be running in it on web-01. Closing the tab ends it."),
      (
        .program("rsync"),
        false,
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
        PersistenceNote(text: "Until you fix the path, tabs end when the connection does."),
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
    func report(os: OSDetector.Result?, tmux: TmuxDetection?) -> String {
      HostTester.report(HostTester.Findings(os: os, tmux: tmux), settings: settings)
    }
    let rocky = OSDetector.Result(family: .rocky, version: "9")
    #expect(
      report(os: rocky, tmux: TmuxDetection(found: Self.tmux))
        == "Connected as ops. Found Rocky 9 and tmux 3.2a."
    )
    #expect(report(os: rocky, tmux: TmuxDetection()) == "Connected as ops. Found Rocky 9.")
    // Too old to use, which the settings below explain.
    #expect(
      report(os: rocky, tmux: TmuxDetection(found: Self.old)) == "Connected as ops. Found Rocky 9."
    )
    #expect(
      report(os: nil, tmux: TmuxDetection(found: Self.tmux))
        == "Connected as ops. Couldn't tell which OS it runs. Found tmux 3.2a."
    )
  }
}
