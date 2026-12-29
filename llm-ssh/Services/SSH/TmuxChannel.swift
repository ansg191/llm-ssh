import Foundation
import Synchronization

/// A shell inside tmux, on a channel that runs tmux in control mode.
///
/// tmux keeps the screen and the scrollback, so the shell outlives the channel. Plain
/// `tmux attach` would draw all of it on the terminal's alternate screen, where a prompt looks like
/// a full-screen program and nothing scrolls back. In control mode tmux passes on what the program
/// wrote, and hands over the rest on request.
nonisolated final class TmuxChannel: TerminalShell {
  enum Failure: LocalizedError {
    /// tmux ended or complained before the session was there, maybe with a reason.
    case notStarted(String)
    /// tmux didn't say anything for too long.
    case noAnswer

    /// The start of a sentence, such as "tmux didn't start".
    var summary: String {
      switch self {
      case .notStarted(""): "tmux didn't start"
      case .notStarted(let reason): "tmux didn't start (\(reason))"
      case .noAnswer: "tmux didn't answer"
      }
    }

    var errorDescription: String? { summary + "." }
  }

  let session: String
  let server: TmuxServer
  /// Whether the session is an old one that was still there.
  let start: TmuxServer.Start
  let openedAt = ContinuousClock.now
  private let channel: SSHChannel
  private let conversation: Mutex<TmuxConversation>
  /// Tells the conversation when a second has passed.
  private let clock = Mutex<Task<Void, Never>?>(nil)

  private init(
    session: String,
    server: TmuxServer,
    start: TmuxServer.Start,
    channel: SSHChannel,
    conversation: consuming sending TmuxConversation
  ) {
    self.session = session
    self.server = server
    self.start = start
    self.channel = channel
    self.conversation = Mutex(conversation)
  }

  /// Attaches to a session, or makes it if it isn't there.
  ///
  /// Returns once tmux has answered, so the session exists from then on. `limit` is how long that
  /// may take.
  @concurrent
  static func open(
    session: String,
    on server: TmuxServer,
    over connection: SSHConnection,
    columns: Int,
    rows: Int,
    limit: Duration = .seconds(20)
  ) async throws -> TmuxChannel {
    let channel = try await connection.start(
      server.startCommand(session: session, columns: columns, rows: rows)
    )
    // Closing the channel ends the wait below.
    let deadline = ContinuousClock.now + limit
    let timer = Task {
      try await Task.sleep(until: deadline)
      channel.close()
    }
    defer { timer.cancel() }
    var conversation = TmuxConversation(
      session: session,
      columns: columns,
      rows: rows,
      secondsBetweenSigns: max(server.checkInterval * 2 / 3, 1)
    )
    while conversation.start == nil || !conversation.isReady {
      switch await channel.read() {
      case .output(let bytes):
        let commands = conversation.receive(bytes)
        if !commands.isEmpty { channel.write(commands) }
        guard conversation.failure == nil else { fallthrough }
      case .closed(_, connectionLost: false):
        channel.close()
        guard ContinuousClock.now < deadline else { throw Failure.noAnswer }
        throw Failure.notStarted(conversation.failureReason)
      case .closed(_, connectionLost: true):
        throw SSHClientError.connectionClosed
      case nil:
        channel.close()
        guard Task.isCancelled || ContinuousClock.now < deadline else { throw Failure.noAnswer }
        throw CancellationError()
      }
    }
    let shell = TmuxChannel(
      session: session,
      server: server,
      start: conversation.start ?? .created,
      channel: channel,
      conversation: conversation
    )
    shell.startClock()
    return shell
  }

  deinit { clock.withLock { $0?.cancel() } }

  private func startClock() {
    let task = Task { [weak self] in
      while (try? await Task.sleep(for: .seconds(1))) != nil {
        self?.converse { $0.secondPassed() }
      }
    }
    clock.withLock { $0 = task }
  }

  /// tmux answers the programs in its panes itself.
  var answersQueries: Bool { true }

  @concurrent
  func nextEvent() async -> ShellEvent? {
    while true {
      if let event = conversation.withLock({ $0.nextEvent() }) {
        if case .closed = event { close() }
        return event
      }
      switch await channel.read() {
      case .output(let bytes):
        converse { $0.receive(bytes) }
      case .closed(let exitStatus, let connectionLost):
        return .closed(exitStatus: exitStatus, connectionLost: connectionLost)
      case nil:
        return nil
      }
    }
  }

  func write(_ bytes: ArraySlice<UInt8>) { converse { $0.type(bytes) } }

  func resize(columns: Int, rows: Int) { converse { $0.resize(columns: columns, rows: rows) } }

  /// Asks for the whole screen, for a terminal that shows it differently than tmux.
  func redraw() { converse { $0.redraw() } }

  /// Detaches: tmux sees the end of its input.
  func close() {
    clock.withLock { $0?.cancel() }
    channel.close()
  }

  /// Sends what the conversation comes up with, in order.
  private func converse(_ body: (inout sending TmuxConversation) -> [UInt8]) {
    conversation.withLock {
      let commands = body(&$0)
      if !commands.isEmpty { channel.write(commands) }
    }
  }
}

/// What Tern and tmux say to each other about one session, apart from sending it.
///
/// Functions that return bytes return the commands to send next.
nonisolated struct TmuxConversation: ~Copyable, Sendable {
  /// How much scrollback comes back, which is all that SwiftTerm keeps.
  static let historyLines = 500
  /// How many seconds of output tmux holds for a connection that doesn't take it.
  ///
  /// After that it drops them, and Tern asks for the screen instead, which has all that still fits
  /// on the terminal. More would only take memory on the server, and delay what Ctrl-C does.
  static let patience = 3
  /// The names of the subscriptions: which program has the terminal, and whether it shows the
  /// alternate screen.
  private static let (programValue, alternateValue) = ("program", "alternate")

  /// What Tern waits for an answer to.
  ///
  /// The commands on one line are run together, with no output in between. If one fails, the rest
  /// aren't run.
  private struct Request {
    enum Purpose {
      case setUp
      case mainScreen
      case alternateScreen
      case cursorRow
      case other
    }

    var purpose: Purpose
    var commandCount: Int
    /// The terminal's size when it was sent.
    var columns: Int
    var rows: Int
    var replies: [TmuxControlParser.Reply] = []
  }

  let session: String
  /// Whether the session is old or new, as soon as that's known.
  private(set) var start: TmuxServer.Start?
  /// Why tmux gave up, if it did.
  private(set) var failure: String?
  /// The last that tmux said outside of the protocol before the session was there.
  private var complaint = ""
  /// Why there's no session, on one line for the user, or empty if tmux didn't say.
  var failureReason: String {
    let reason = [failure, complaint].compactMap(\.self).first { !$0.isEmpty } ?? ""
    let words = reason.components(separatedBy: .controlCharacters).filter { !$0.isEmpty }
    return String(words.joined(separator: " ").prefix(200))
  }
  /// The session is there, and typing reaches it.
  var isReady: Bool { pane != nil }

  private var parser = TmuxControlParser()
  private var requests: [Request] = []
  private var events: [ShellEvent] = []
  /// The start of what came before the marker.
  private var preamble: [UInt8] = []
  private var pane: String?
  private var columns: Int
  private var rows: Int
  /// Whether the screen is on its way.
  ///
  /// Until it's there, output is left out if the terminal missed something before it. The screen
  /// includes it.
  private var isRestoring = false
  /// Whether the last event was a screen, which the terminal may not have shown yet.
  private var isShowingScreen = false
  /// Whether the next output is the first since a screen, and may start inside a character.
  private var followsScreen = false
  /// Whether the terminal has shown everything that the pane had to show.
  private var isUpToDate = true
  /// Whether the main screen behind a full-screen program is only a guess.
  ///
  /// tmux gives the main screen its size, and Tern the right text for it, once the program ends.
  private var hasStaleMainScreen = false
  /// Whether there are more rows since the terminal was last compared with tmux.
  private var hasUncheckedRows = false
  private var hasSetUp = false
  private var hasEnded = false

  private let secondsBetweenSigns: Int
  private var seconds = 0
  private var signCount = 0
  /// Whether anything came in since the last second passed, or since the last nudge.
  private var hasNews = false
  private var hasNewsSinceNudge = true
  /// Whether the program wrote something since the last nudge.
  private var hasOutputSinceNudge = false

  init(session: String, columns: Int, rows: Int, secondsBetweenSigns: Int = 20) {
    self.session = session
    self.columns = columns
    self.rows = rows
    self.secondsBetweenSigns = secondsBetweenSigns
  }

  /// The next event for the terminal, which is done with the one before by the time it asks.
  mutating func nextEvent() -> ShellEvent? {
    let event = events.isEmpty ? nil : events.removeFirst()
    if case .screen = event { isShowingScreen = true } else { isShowingScreen = false }
    return event
  }

  // MARK: From tmux

  mutating func receive(_ bytes: [UInt8]) -> [UInt8] {
    var bytes = bytes
    var commands: [UInt8] = []
    hasNews = true
    if start == nil {
      preamble += bytes
      guard let (start, rest) = Self.findMarker(in: preamble) else {
        // Nobody's startup files say that much. Keep the end, where the marker may have begun.
        if preamble.count > 1 << 20 { preamble.removeFirst(preamble.count - 1024) }
        return []
      }
      self.start = start
      preamble = []
      bytes = rest
      // An old session waits for its screen, and what comes before is part of that.
      isRestoring = start == .attached
      isUpToDate = start == .created
    }
    for message in parser.read(bytes) where !hasEnded {
      switch message {
      case .output(let pane, var bytes):
        hasOutputSinceNudge = true
        // While a redraw is on its way, the terminal still has to hear of modes that change.
        guard !isRestoring || isUpToDate, self.pane == nil || self.pane == pane else { continue }
        if followsScreen {
          // tmux doesn't say which character it's in the middle of, so that one is lost.
          bytes = Array(bytes.drop { (0x80...0xBF).contains($0) })
          followsScreen = bytes.isEmpty
        }
        guard !bytes.isEmpty else { continue }
        // Many small pieces make one event.
        if case .output(let before)? = events.last {
          events[events.count - 1] = .output(before + bytes)
        } else {
          events.append(.output(bytes))
        }
      case .reply(let reply):
        commands += receive(reply)
      case .attached:
        // tmux may read commands before it has a session, and then they'd fail.
        if !hasSetUp { commands += setUp() }
      case .paused(let pane):
        guard pane == self.pane else { continue }
        isUpToDate = false
        // The screen that is on its way comes from after this.
        if !isRestoring { commands += requestScreen(.mainScreen) }
      case .value(name: Self.programValue, let program):
        events.append(.program(Self.programName(program)))
      case .value(name: Self.alternateValue, "0"):
        if hasStaleMainScreen, !isRestoring { commands += requestScreen(.mainScreen) }
      case .value:
        continue
      case .text(let line):
        if !isReady { complaint = line }
      case .exit(let reason):
        end(because: reason)
      }
    }
    // Before the phone runs out of memory.
    if parser.isOverflowing { end(because: "The server sent something that tmux wouldn't.") }
    return commands
  }

  private mutating func end(because reason: String?) {
    guard !hasEnded else { return }
    hasEnded = true
    parser = TmuxControlParser()
    if !isReady, failure == nil { failure = reason ?? "" }
    events.append(.closed(exitStatus: nil, connectionLost: false))
  }

  /// The name to show for what tmux calls the current command.
  private static func programName(_ command: String) -> String? {
    let name = command.split(separator: "/").last.map(String.init) ?? ""
    // On Rocky and its kin, cat, tail and many more are one program with this name.
    return name.isEmpty || name == "coreutils" ? nil : name
  }

  private static func findMarker(
    in bytes: [UInt8]
  ) -> (start: TmuxServer.Start, rest: [UInt8])? {
    var rest = bytes[...]
    while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
      let words = String(decoding: rest[..<newline], as: UTF8.self).split(separator: " ")
      rest = rest[(newline + 1)...]
      if words.count == 2, words[0] == TmuxServer.marker,
        let start = TmuxServer.Start(rawValue: String(words[1]))
      {
        return (start, Array(rest))
      }
    }
    return nil
  }

  private mutating func receive(_ reply: TmuxControlParser.Reply) -> [UInt8] {
    guard reply.isRequested else {
      // The commands that tmux was started with. Without them there's no session.
      if !reply.succeeded, failure == nil { failure = Self.text(reply) }
      return []
    }
    guard var request = requests.first else { return [] }
    request.replies.append(reply)
    guard request.replies.count == request.commandCount || !reply.succeeded else {
      requests[0] = request
      return []
    }
    requests.removeFirst()
    switch request.purpose {
    case .setUp:
      guard reply.succeeded, let line = reply.lines.first, let state = TmuxScreen.State(line) else {
        if failure == nil { failure = Self.text(reply) }
        return []
      }
      pane = state.pane
      return subscribe(to: state.pane) + (start == .attached ? requestScreen(.mainScreen) : [])
    case .mainScreen, .alternateScreen:
      return receiveScreen(request)
    case .cursorRow:
      let words = String(decoding: reply.lines.first ?? [], as: UTF8.self).split(separator: " ")
      guard reply.succeeded, words.count == 2, let row = Int(words[0]) else { return [] }
      // That's the cursor of the full-screen program, which says nothing about the main screen.
      if words[1] == "1" { hasStaleMainScreen = true }
      if request.columns == columns, request.rows == rows, !isRestoring {
        hasUncheckedRows = false
        events.append(.cursorRow(row))
      }
      return []
    case .other:
      return []
    }
  }

  private static func text(_ reply: TmuxControlParser.Reply) -> String {
    reply.lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
  }

  // MARK: The screen

  /// Asks for the screen as it is now.
  ///
  /// What it takes depends on which screen is showing, and only the answer says that.
  private mutating func requestScreen(_ purpose: Request.Purpose) -> [UInt8] {
    guard let pane else { return [] }
    isRestoring = true
    let capture = "capture-pane -p -e -t \(pane)"
    let history = "\(capture) -J -S -\(Self.historyLines)"
    return request(
      purpose,
      [
        "resize-window -t \(pane) -x \(columns) -y \(rows)",
        // From here on output comes again, if it was paused.
        "refresh-client -A '\(pane):continue'",
        "display-message -p -t \(pane) '\(TmuxScreen.State.format)'",
        "capture-pane -p -P -C -t \(pane)",
      ]
        + (purpose == .alternateScreen
          ? ["\(history) -E -1", "\(capture) -N -a -q", "\(capture) -N"]
          : [history, "\(capture) -N"])
    )
  }

  private mutating func receiveScreen(_ request: Request) -> [UInt8] {
    let replies = request.replies
    guard replies.count == request.commandCount, replies.last?.succeeded == true,
      let line = replies[2].lines.first, let state = TmuxScreen.State(line)
    else {
      // The pane is gone, and tmux is about to say so.
      isRestoring = false
      return []
    }
    // If it hasn't got the size that was asked for, somebody split the window in another client.
    let isCurrent = request.columns == columns && request.rows == rows
    guard isCurrent || (state.columns == columns && state.rows == rows) else {
      return requestScreen(state.isAlternate ? .alternateScreen : .mainScreen)
    }
    var screen: TmuxScreen
    switch (request.purpose, state.isAlternate) {
    case (.alternateScreen, true):
      // Without any history, a capture up to the last line of it returns the first row instead.
      let history = state.historySize > 0 ? replies[4].lines : []
      screen = TmuxScreen(
        state: state,
        lines: history + replies[5].lines,
        savedRowCount: replies[5].lines.count,
        visibleRows: replies[6].lines
      )
    case (.mainScreen, false):
      screen = TmuxScreen(state: state, lines: replies[4].lines, visibleRows: replies[5].lines)
    case (_, let isAlternate):
      return requestScreen(isAlternate ? .alternateScreen : .mainScreen)
    }
    screen.unfinished = TmuxControlParser.unescape(replies[3].lines.first ?? [])
    screen.isRedraw = isUpToDate
    isRestoring = false
    isUpToDate = true
    hasUncheckedRows = false
    followsScreen = true
    hasStaleMainScreen = state.isAlternate
    events.append(.screen(screen))
    return []
  }

  // MARK: To tmux

  private mutating func setUp() -> [UInt8] {
    let target = "=\(session):"
    hasSetUp = true
    return request(
      .setUp,
      [
        "refresh-client -f pause-after=\(Self.patience)",
        "display-message -p -t '\(target)' '\(TmuxScreen.State.format)'",
      ]
    )
  }

  /// Asks tmux to say when one of the values changes.
  ///
  /// They're the pane's, even if there's only one. Up to tmux 3.6 the server crashes, with all
  /// sessions, if a session ends while a client that's behind has asked for a value of the session.
  private mutating func subscribe(to pane: String) -> [UInt8] {
    // Empty while the shell itself has the terminal.
    let program =
      "#{?#{==:#{pane_current_command},#{b:default-shell}},,#{pane_current_command}}"
    return request(
      .other,
      [
        "refresh-client -B '\(Self.programValue):\(pane):\(program)'",
        "refresh-client -B '\(Self.alternateValue):\(pane):#{alternate_on}'",
      ]
    )
  }

  /// Tells tmux about the terminal's new size.
  ///
  /// SwiftTerm and tmux wrap long lines differently when the width changes, and a screen on its way
  /// is for the old size, so either takes a new screen. When there are more rows, they may fill
  /// them differently, and the cursor shows if they did.
  mutating func resize(columns: Int, rows: Int) -> [UInt8] {
    guard columns > 0, rows > 0, columns != self.columns || rows != self.rows else { return [] }
    let hasPendingScreen =
      isShowingScreen
      || events.contains { if case .screen = $0 { true } else { false } }
    let needsScreen = columns != self.columns || hasPendingScreen
    if rows > self.rows { hasUncheckedRows = true }
    self.columns = columns
    self.rows = rows
    // The screen that was asked for has the wrong size now, so it's asked for again.
    guard let pane, !isRestoring, !hasEnded else { return [] }
    if needsScreen { return requestScreen(.mainScreen) }
    let resize = "resize-window -t \(pane) -x \(columns) -y \(rows)"
    guard hasUncheckedRows else { return request(.other, [resize]) }
    let question = "display-message -p -t \(pane) '#{cursor_y} #{alternate_on}'"
    return request(.cursorRow, [resize, question])
  }

  mutating func redraw() -> [UInt8] {
    guard !isRestoring, !hasEnded else { return [] }
    return requestScreen(.mainScreen)
  }

  /// Keeps the conversation going, once a second.
  ///
  /// When tmux drops output that wasn't read, it can forget to send what waited behind it, until
  /// the next command. That may be replies, or that it dropped something. So if nothing comes in
  /// any more, while replies are missing or after output, it gets a command.
  mutating func secondPassed() -> [UInt8] {
    seconds += 1
    if hasNews { hasNewsSinceNudge = true }
    let mayBeStuck = hasOutputSinceNudge || (hasNewsSinceNudge && !requests.isEmpty)
    let needsNudge = !hasNews && mayBeStuck
    hasNews = false
    guard needsNudge || seconds.isMultiple(of: secondsBetweenSigns) else { return [] }
    if needsNudge { (hasNewsSinceNudge, hasOutputSinceNudge) = (false, false) }
    return signOfLife()
  }

  /// Tells the loop next to tmux's client that Tern is still there.
  private mutating func signOfLife() -> [UInt8] {
    guard let pane, !hasEnded else { return [] }
    signCount += 1
    return request(.other, ["set-option -t \(pane) \(TmuxServer.signOfLife) \(signCount)"])
  }

  mutating func type(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
    guard let pane, !hasEnded else { return [] }
    var commands: [UInt8] = []
    var rest = bytes
    while !rest.isEmpty {
      // In hexadecimal, so that nothing in it means something to tmux.
      let keys = rest.prefix(256).map { String($0, radix: 16) }.joined(separator: " ")
      rest = rest.dropFirst(256)
      commands += request(.other, ["send-keys -t \(pane) -H \(keys)"])
    }
    return commands
  }

  private mutating func request(_ purpose: Request.Purpose, _ commands: [String]) -> [UInt8] {
    requests.append(
      Request(purpose: purpose, commandCount: commands.count, columns: columns, rows: rows)
    )
    return Array((commands.joined(separator: " ; ") + "\n").utf8)
  }
}
