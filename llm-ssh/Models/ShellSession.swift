import Foundation
import Observation
import SwiftData
import SwiftTerm

#if canImport(UIKit)
  import UIKit
#else
  import AppKit
#endif

/// One terminal tab: a shell plus the SwiftTerm view that renders it.
///
/// The tab owns its view, so the screen and scrollback survive navigating away and back.
@Observable
final class ShellTab: Identifiable {
  let id = UUID()
  var title: String
  private(set) var isRunning = false
  /// The name of the tab's tmux session, if it has one.
  ///
  /// The shell in there goes on without a connection, and this is how to get back to it.
  fileprivate(set) var tmuxSession: String?
  /// The program that has the terminal, or nil for the shell itself.
  ///
  /// Only tabs in tmux know.
  private(set) var program: String?
  /// Whether the shell on screen is one that goes on without a connection.
  ///
  /// It isn't while a plain shell stands in for a session that can't be reached.
  private(set) var keepsRunning = false

  @ObservationIgnored let terminalView: SwiftTerm.TerminalView
  @ObservationIgnored fileprivate var shell: SSHChannel?
  /// When that shell came.
  @ObservationIgnored fileprivate var shownSince = ContinuousClock.now
  /// Feeds the shell's output to the view, and ends after the last of it.
  ///
  /// Nil until the first shell.
  @ObservationIgnored fileprivate var reader: Task<Void, Never>?
  /// Why it's here without the user having asked for it, until it has a shell.
  @ObservationIgnored fileprivate var reason: String?
  /// The address that its last shell ran at.
  @ObservationIgnored fileprivate var address: String?
  @ObservationIgnored fileprivate weak var session: ShellSession?
  /// True while the view reads output, when all that it sends are answers to it.
  @ObservationIgnored private var isReceiving = false

  init(title: String, tmuxSession: String? = nil) {
    self.title = title
    self.tmuxSession = tmuxSession
    terminalView = SwiftTerm.TerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
    TerminalStyle.apply(to: terminalView)
    #if canImport(UIKit)
      // SessionView draws its own key bar inside the layout, so it clears the home indicator
      // and the screen corners when the software keyboard is hidden.
      terminalView.inputAccessoryView = nil
    #endif
    terminalView.terminalDelegate = self
  }

  var columns: Int { terminalView.getTerminal().cols }

  var rows: Int { terminalView.getTerminal().rows }

  /// How many lines the terminal keeps above the screen.
  ///
  /// Only change it before a shell comes: tmux has to know how much to send.
  var scrollbackLines: Int {
    get { terminalView.getTerminal().options.scrollback }
    set {
      guard newValue != scrollbackLines else { return }
      terminalView.getTerminal().changeScrollback(newValue)
    }
  }

  /// What to call the tab: the program in it, or else its title.
  var label: String { program ?? title }

  /// How a shell comes into a tab.
  fileprivate enum Arrival {
    /// The tab's own shell is back, and brings its screen along.
    case returning
    /// It starts from nothing, with a note about why if the tab had something else before.
    case new(note: String?)
  }

  /// Starts showing a shell.
  ///
  /// - Parameters:
  ///   - shell: The shell to show.
  ///   - arrival: How it comes into the tab.
  ///   - onExit: Runs after the shell's last output, unless the connection went away. It gets the
  ///     exit status, if there is one.
  fileprivate func attach(
    _ shell: SSHChannel,
    as arrival: Arrival,
    onExit: @escaping (Int?) -> Void
  ) {
    if case .new(let note) = arrival {
      program = nil
      if reader != nil { startOver() }
      if let note = note ?? (reader != nil ? "new shell" : nil) { self.note(note) }
    }
    self.shell = shell
    shownSince = .now
    reason = nil
    address = session?.address
    isRunning = true
    keepsRunning = shell.tmux != nil
    // One chunk at a time: the server only sends more once this much is on screen, so Ctrl-C
    // works right away even in the middle of a flood.
    reader = Task { [weak self] in
      while let event = await shell.read() {
        guard let self, self.shell === shell else {
          // Detached meanwhile, and maybe showing another shell already. A tmux client that can't
          // get rid of its output could hang, so this goes on until the channel closes.
          if case .closed = event { return }
          continue
        }
        switch event {
        case .output(let bytes):
          receive(bytes)
        case .screen(let screen, let unfinished, let isRedraw):
          show(screen, unfinished: unfinished, isRedraw: isRedraw)
        case .cursorRow(let row):
          if terminalView.getTerminal().getCursorLocation().y != row { shell.redraw() }
        case .program(let name):
          program = name
        case .closed(let exitStatus, let connectionLost):
          if !connectionLost { onExit(exitStatus) }
          return
        }
      }
    }
  }

  fileprivate func detach() {
    shell = nil
    isRunning = false
  }

  /// Gets the terminal ready for a new shell, below the output of the one before.
  private func startOver() {
    // A program that was cut off had no chance to clean up. Leave its full screen, or the new
    // shell would start in there, and stop reporting touches, focus and pastes to it.
    if terminalView.getTerminal().isCurrentBufferAlternate {
      terminalView.feed(text: "\u{1B}[?1049l")
    }
    terminalView.feed(text: "\u{1B}[?1000;1004;2004l\u{1B}[!p")
  }

  func receive(_ bytes: [UInt8]) {
    isReceiving = true
    defer { isReceiving = false }
    terminalView.feed(byteArray: bytes[...])
  }

  /// Shows a whole screen from tmux in place of what's there.
  ///
  /// - Parameters:
  ///   - screen: What the terminal has to print for it.
  ///   - unfinished: The start of an escape sequence that the program hasn't finished yet.
  ///   - isRedraw: Whether it's only a redraw. That keeps what tmux can't tell, since the terminal
  ///     knows it then.
  func show(_ screen: [UInt8], unfinished: [UInt8], isRedraw: Bool) {
    var screen = screen
    // Where somebody reads who has scrolled up.
    var position: Double?
    if isRedraw {
      let terminal = terminalView.getTerminal()
      let pastesInBrackets = terminal.bracketedPasteMode
      let keyboardFlags = terminal.keyboardEnhancementFlags.rawValue
      screen += "\u{1B}[?2004\(pastesInBrackets ? "h" : "l")\u{1B}[=\(keyboardFlags)u".utf8
      if terminalView.canScroll, terminalView.scrollPosition < 1 {
        position = terminalView.scrollPosition
      }
    }
    receive(screen + unfinished)
    // SwiftTerm rounds down to a row, so this is a little more than what it said.
    if let position, terminalView.canScroll { terminalView.scroll(toPosition: position + 1e-9) }
  }

  /// Prints a dim status line, e.g. "[disconnected]".
  func note(_ text: String) {
    terminalView.feed(text: "\r\n\u{1B}[2m[\(text)]\u{1B}[0m\r\n")
  }

  /// The last `lines` lines of the screen and scrollback, without trailing blank lines.
  func recentText(lines: Int) -> String {
    let data = terminalView.getTerminal().getBufferAsData()
    var rows = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
    while let last = rows.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
      rows.removeLast()
    }
    return rows.suffix(lines).joined(separator: "\n")
  }

  func unfocus() {
    #if canImport(UIKit)
      _ = terminalView.resignFirstResponder()
    #else
      if terminalView.window?.firstResponder === terminalView {
        terminalView.window?.makeFirstResponder(nil)
      }
    #endif
  }

  func focus() {
    #if canImport(UIKit)
      _ = terminalView.becomeFirstResponder()
    #else
      terminalView.window?.makeFirstResponder(terminalView)
    #endif
  }
}

extension ShellTab: TerminalViewDelegate {
  func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
    guard let shell else { return }
    // Programs ask the terminal things, and tmux has answered already. A second answer would end up
    // as typed text.
    if isReceiving, shell.tmux != nil { return }
    shell.write(data)
  }

  func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
    shell?.resize(columns: newCols, rows: newRows)
  }

  func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {
    if !title.isEmpty { self.title = title }
  }

  func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}

  func scrolled(source: SwiftTerm.TerminalView, position: Double) {}

  func bell(source: SwiftTerm.TerminalView) {}

  func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}

  func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}

  func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
    if let text = String(data: content, encoding: .utf8) { Clipboard.copy(text) }
  }

  /// Remote programs can't read the clipboard: OSC 52 reads are a data-exfiltration channel.
  func clipboardRead(source: SwiftTerm.TerminalView) -> Data? { nil }

  /// Links from the remote side are not opened automatically.
  func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {}
}

/// Colors and font matching the app theme.
enum TerminalStyle {
  /// The text color as 0xRRGGBB, for tmux to tell programs that ask.
  nonisolated static let foreground: UInt32 = 0xE6E8EB
  /// The background color as 0xRRGGBB, for the same purpose.
  nonisolated static let background: UInt32 = 0x0B0D10

  static func apply(to view: SwiftTerm.TerminalView) {
    #if canImport(UIKit)
      view.nativeBackgroundColor = UIColor(
        red: 0x0B / 255,
        green: 0x0D / 255,
        blue: 0x10 / 255,
        alpha: 1
      )
      view.nativeForegroundColor = UIColor(
        red: 0xE6 / 255,
        green: 0xE8 / 255,
        blue: 0xEB / 255,
        alpha: 1
      )
      view.caretColor = UIColor(red: 0xF5 / 255, green: 0xB4 / 255, blue: 0x54 / 255, alpha: 1)
      view.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
      view.keyboardAppearance = .dark
    #else
      view.nativeBackgroundColor = NSColor(
        red: 0x0B / 255,
        green: 0x0D / 255,
        blue: 0x10 / 255,
        alpha: 1
      )
      view.nativeForegroundColor = NSColor(
        red: 0xE6 / 255,
        green: 0xE8 / 255,
        blue: 0xEB / 255,
        alpha: 1
      )
      view.caretColor = NSColor(red: 0xF5 / 255, green: 0xB4 / 255, blue: 0x54 / 255, alpha: 1)
      view.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    #endif
  }
}

/// A server key waiting for the user's trust decision (first connection).
struct HostKeyPrompt: Identifiable {
  let id = UUID()
  let hostName: String
  let address: String
  let key: PresentedHostKey
  let continuation: CheckedContinuation<Void, Error>
}

/// A server whose key no longer matches the stored one.
struct HostKeyChange: Identifiable, Equatable {
  let id = UUID()
  let hostName: String
  let address: String
  let identity: String
  let stored: PresentedHostKey
  let presented: PresentedHostKey

  static func == (lhs: HostKeyChange, rhs: HostKeyChange) -> Bool { lhs.id == rhs.id }
}

/// A live (or reconnectable) SSH session to one saved host.
@Observable
final class ShellSession {
  enum Phase: Equatable {
    case idle
    case connecting(String)
    case connected
    /// Over for a reason of its own, such as a shell that exited, with that reason for the user.
    case disconnected(String)
    /// The connection went away under a live session, with the reason for the user.
    case lost(String)
    case failed(String)
  }

  let hostID: PersistentIdentifier
  private(set) var hostName: String
  private(set) var phase: Phase = .idle {
    didSet {
      if phase != .connected { notice = nil }
      onPhaseChange?()
    }
  }
  private(set) var tabs: [ShellTab] = []
  var selectedTabID: UUID?
  private(set) var keyExchange: KeyExchange?
  private(set) var serverBanner: String?
  private(set) var hostKeyFingerprint: String?
  var hostKeyPrompt: HostKeyPrompt?
  var hostKeyChange: HostKeyChange?
  /// A tab that waits for the user to say whether what runs in it may end.
  var closingTab: ClosingTab?
  /// Set when connecting brings tabs back that kept running, for the user to see for a moment.
  var notice: Notice?

  struct ClosingTab {
    let tab: ShellTab
    /// What closing it would do.
    let consequence: String
  }

  struct Notice: Equatable {
    let id = UUID()
    let text: String
  }

  /// Runs after every change of `phase`, also in the background, where views don't update.
  @ObservationIgnored var onPhaseChange: (() -> Void)?
  @ObservationIgnored private var connection: SSHConnection?
  /// Bumped on every connect or disconnect, so stale callbacks do nothing.
  @ObservationIgnored private var generation = 0
  /// Where the connection goes, even if the host's settings change meanwhile.
  @ObservationIgnored fileprivate var address = ""
  /// Whether there should be a terminal once the connection is up.
  @ObservationIgnored private var wantsTerminal = false
  @ObservationIgnored private let context: ModelContext
  /// The name of the tmux server that tabs run on.
  ///
  /// Tests use their own, and go from one to another as if they were on two machines.
  @ObservationIgnored var tmuxSocket: String
  /// Tells how much scrollback a tab gets with its next shell.
  @ObservationIgnored private let scrollbackLimit: () -> ScrollbackLimit
  /// The look for tmux on this connection, for the path that was set at the time.
  @ObservationIgnored private var tmuxSearch: TmuxSearch?
  /// What the look for tmux on this connection found.
  private var tmuxDetection: TmuxDetection?
  /// Why the tabs that the user had aren't there, if the search found out.
  @ObservationIgnored private var reasonForNewTab: String?
  private static let endedSession = "this session ended on the server"
  /// Whether tmux is there but the last tab on this connection couldn't start in it.
  private var isTmuxFailing = false
  /// Bumped when the user goes away and no longer waits for a question about closing a tab.
  @ObservationIgnored private var closeRequests = 0
  /// How many times tabs are being opened right now.
  @ObservationIgnored private var openingCount = 0
  /// Why the session ends if those tabs get no shell either.
  @ObservationIgnored private var endReason: String?
  /// The latest work on this connection that ends closed tabs, which waits for all before it.
  ///
  /// Tabs that open on the same connection don't have to wait for it: there, Rust does one after
  /// the other.
  @ObservationIgnored private var cleanup: Task<Void, Never>?
  /// The last connection, while it still finishes what was starting or ending in tmux.
  @ObservationIgnored private weak var endingConnection: SSHConnection?
  /// The work that still starts or ends something in tmux on earlier connections.
  ///
  /// The next connection waits for it: tmux may crash if things start or end at the same time.
  @ObservationIgnored private var ending: Task<Void, Never>?
  /// The coding agents that Tern is attached to over this connection.
  @ObservationIgnored private var attachedAgents: Set<UUID> = []
  /// The coding agents that have a channel of this connection, or are about to.
  @ObservationIgnored private var agentSlots: Set<UUID> = []
  /// How many looks for agents are going on.
  private var agentSearches = 0
  /// What the agents were started as that somebody uses, attached or not.
  @ObservationIgnored var usedHolderIDs: Set<String> = []
  /// Why the connection would have ended already if no agents used it, for the user.
  private(set) var reasonWithoutTerminal: String?

  init(
    host: HostRecord,
    context: ModelContext,
    tmuxSocket: String = TmuxServer.defaultSocket,
    scrollbackLimit: @escaping () -> ScrollbackLimit = { .standard }
  ) {
    hostID = host.persistentModelID
    hostName = host.name
    self.context = context
    self.tmuxSocket = tmuxSocket
    self.scrollbackLimit = scrollbackLimit
  }

  var isBusy: Bool {
    if case .connecting = phase { return true }
    return false
  }

  var isLive: Bool { phase == .connected || isBusy }

  /// Whether it isn't known yet which coding agents the server has now.
  var isLookingForAgents: Bool { isBusy || agentSearches > 0 }

  var selectedTab: ShellTab? {
    tabs.first { $0.id == selectedTabID } ?? tabs.first
  }

  // MARK: Connecting

  /// Connects and opens the terminal tabs.
  ///
  /// A task connects without a terminal; opening the host later adds one.
  func connect(openTerminal: Bool = true) async {
    guard !isLive else { return }
    generation += 1
    let attempt = generation
    wantsTerminal = openTerminal
    hostKeyChange = nil
    remoteShell = nil
    tmuxSearch = nil
    tmuxDetection = nil
    reasonForNewTab = nil
    isTmuxFailing = false
    endReason = nil
    reasonWithoutTerminal = nil
    if let endingConnection {
      // The new tabs wait for what it still does. If its link is dead, that would take long.
      Task {
        try? await Task.sleep(for: .seconds(2))
        endingConnection.close()
      }
    }

    guard let host = context.model(for: hostID) as? HostRecord else {
      phase = .failed("This host no longer exists.")
      return
    }
    hostName = host.name
    do {
      guard host.proxyJump.isEmpty else { throw SSHClientError.proxyJumpUnsupported }
      guard !host.user.isEmpty else {
        throw SSHClientError.connectFailed("Add a user name for \(host.name) in the host settings.")
      }
      guard let identity = signInIdentity(for: host) else {
        throw SSHClientError.connectFailed(
          "No key to sign in with. Create or import a key in Keys, or pick one for this host."
        )
      }
      let snapshot = identity.loaderSnapshot
      let (hostname, port, user, name, address) = (
        host.hostname, host.port, host.user, host.name, host.address
      )
      let trustIdentity = HostKeyTrust.identity(host: hostname, port: port)
      self.address = address

      phase = .connecting("Unlocking “\(snapshot.name)”…")
      let key = try await Task.detached(priority: .userInitiated) {
        try SSHIdentityLoader.signingKey(for: snapshot, host: name)
      }.value
      guard attempt == generation else { return }

      phase = .connecting("Connecting to \(hostname)…")
      let connection = try await SSHConnection.connect(
        host: hostname,
        port: port,
        username: user,
        privateKey: key
      ) { [weak self] hostKey in
        guard let self else { throw HostKeyError.rejected }
        try await self.verify(hostKey, identity: trustIdentity, address: address, attempt: attempt)
      }
      guard attempt == generation else {
        connection.close()
        return
      }
      self.connection = connection
      keyExchange = connection.info.keyExchange
      serverBanner = connection.info.serverBanner
      hostKeyFingerprint = connection.info.hostKey.fingerprint

      phase = .connecting("Starting shell…")
      if wantsTerminal || !tabs.isEmpty { matchTabsToKeptSessions() }
      let returned = try await openShells(in: tabs, over: connection)
      // Disconnected just as the last shell opened.
      guard attempt == generation else { return }
      if selectedTabID == nil { selectedTabID = tabs.first?.id }
      phase = .connected
      // Only now: the end of a connection that isn't up yet would go unnoticed.
      watch(connection, attempt: attempt)
      showNotice(returned: returned)
      endClosedTabs()
      // The user may have come while a task was connecting.
      if wantsTerminal { openTabs() }
      refreshAgents(over: connection)
    } catch {
      guard attempt == generation else { return }
      // This attempt is over. Its host key check may only get to run now, and mustn't ask any more.
      generation += 1
      leaveConnection()
      detachRunningTabs()
      // The server may have hung up while the prompt was open.
      answerHostKeyPrompt(trust: false)
      if case HostKeyError.mismatch(let stored, let presented)? = error as? HostKeyError {
        hostKeyChange = HostKeyChange(
          hostName: host.name,
          address: host.address,
          identity: HostKeyTrust.identity(host: host.hostname, port: host.port),
          stored: stored,
          presented: presented
        )
      }
      // Stopping a task cancels the connect that it started. That isn't a failure.
      phase = Task.isCancelled ? .idle : .failed(error.localizedDescription)
    }
  }

  /// Connects again if the connection was lost, unless that would ask for Face ID or a passcode.
  ///
  /// A prompt that nobody asked for would be a surprise, so that's left to the Reconnect button. A
  /// failed attempt isn't a lost connection, so calling this again doesn't repeat it.
  func reconnectIfLost() async {
    guard case .lost = phase,
      let host = context.model(for: hostID) as? HostRecord,
      let identity = signInIdentity(for: host),
      !identity.requiresUserPresence
    else { return }
    // Only the tabs that are there: a task's session has none.
    await connect(openTerminal: false)
  }

  func disconnect() {
    generation += 1
    leaveConnection()
    for tab in tabs { tab.detach() }
    answerHostKeyPrompt(trust: false)
    phase = .idle
  }

  /// Marks the session lost when its connection ends, and checks on the connection when the phone
  /// gets its network back.
  private func watch(_ connection: SSHConnection, attempt: Int) {
    connection.onNetworkRestored { [weak self] in
      Task { @MainActor in await self?.checkAlive() }
    }
    Task { [weak self] in
      let error = await connection.waitUntilClosed()
      // By now the tabs may belong to the next connection.
      guard self?.generation == attempt else { return }
      // Output that arrived before the end goes on screen before the note about it.
      for reader in self?.tabs.compactMap(\.reader) ?? [] { await reader.value }
      self?.connectionClosed(error: error, attempt: attempt)
    }
  }

  /// Called when the app returns to the foreground: iOS may have killed the socket meanwhile.
  ///
  /// Proves the link with a round trip; a dead one is closed and marked lost right away.
  /// False when it was dead.
  @discardableResult
  func checkAlive() async -> Bool {
    guard phase == .connected, let connection else { return false }
    let alive = await connection.ping()
    if !alive, self.connection === connection, phase == .connected {
      connectionClosed(error: connection.abandon(), attempt: generation)
    }
    return alive
  }

  /// Whether the SSH connection's socket is still open.
  var connectionIsActive: Bool { connection?.isActive ?? false }

  /// Marks a connection whose socket died as lost, so connect() can start over.
  func dropIfDead() {
    guard phase == .connected, !connectionIsActive else { return }
    connectionClosed(error: nil, attempt: generation)
  }

  // MARK: Assistant access

  /// The user's login shell on the server, found out once per connection.
  @ObservationIgnored private var remoteShell: String?

  /// Printed by the watchdog when it stopped a command at its time limit.
  nonisolated static let timeLimitMarker = "__TERN_TIME_LIMIT__"

  /// A POSIX sh watchdog that needs only sleep and kill, so it works the same on GNU, BusyBox and
  /// macOS servers.
  ///
  /// sshd starts each exec channel in its own session, so `kill 0` reaches everything the command
  /// started. At the limit it sends TERM, then KILL 10 seconds later. $0 is the login shell, $1 the
  /// command, $2 the limit in seconds. (BusyBox's `timeout` only signals its direct child, which
  /// left grandchildren running.)
  nonisolated static let watchdog = """
    trap 't=1' TERM
    ( trap '' TERM; sleep "$2"; kill -TERM 0; sleep 10; kill -KILL 0 ) </dev/null >/dev/null 2>&1 &
    w=$!
    "$0" -c "$1" &
    c=$!
    wait "$c"
    s=$?
    if [ -n "$t" ]; then wait "$c"; kill -KILL "$w" 2>/dev/null; \
    echo "\(timeLimitMarker)" >&2; exit 124; fi
    kill -KILL "$w" 2>/dev/null
    exit "$s"
    """

  /// Runs a command on its own channel, for the assistant, stopping it after `timeLimit` seconds.
  ///
  /// A `timeLimit` of 0 means no limit: it runs until it ends, the user stops it, or the connection
  /// drops.
  func exec(_ command: String, timeLimit: Int) async throws -> SSHExecResult {
    guard phase == .connected, let connection else { throw SSHClientError.connectionClosed }
    if timeLimit == 0 {
      return try await connection.exec(command, timeout: .seconds(7 * 24 * 3600))
    }
    if remoteShell == nil {
      // Parses the same in sh, bash, zsh and fish.
      let probe = try? await connection.exec("echo $SHELL", timeout: .seconds(10))
      // Disconnected meanwhile. The connection may still be there to end closed tabs.
      guard self.connection === connection else { throw SSHClientError.connectionClosed }
      let path = probe?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      remoteShell = path.hasPrefix("/") && !path.contains(where: \.isWhitespace) ? path : "/bin/sh"
    }
    // The command runs in the user's login shell, as it would without the watchdog.
    let wrapped =
      """
      /bin/sh -c \(Self.shellQuote(Self.watchdog)) \(Self.shellQuote(remoteShell ?? "/bin/sh")) \
      \(Self.shellQuote(command)) \(timeLimit)
      """
    let started = ContinuousClock.now
    // Tern's own limit is a backstop, after the watchdog's TERM and KILL.
    var result = try await connection.exec(wrapped, timeout: .seconds(timeLimit + 20))
    if let range = result.output.range(of: "\n" + Self.timeLimitMarker)
      ?? result.output.range(of: Self.timeLimitMarker)
    {
      result.output.removeSubrange(range)
      result.timedOut = true
    } else if result.exitStatus == nil, ContinuousClock.now - started >= .seconds(timeLimit) {
      // Killed by the watchdog's KILL, after the command ignored TERM.
      result.timedOut = true
    }
    return result
  }

  /// Quotes a string for sh, bash, zsh and fish.
  ///
  /// Fish knows two escapes in between single quotes, `\\` and `\'`, and the other shells don't. A
  /// text could use that to end the quotes. In double quotes, `\\` is the same everywhere.
  nonisolated static func shellQuote(_ text: String) -> String {
    let parts = text.components(separatedBy: "'").map {
      $0.replacingOccurrences(of: #"\"#, with: #"'"\\"'"#)
    }
    return "'" + parts.joined(separator: #"'\''"#) + "'"
  }

  func recentTerminalText(lines: Int) -> String? {
    selectedTab?.recentText(lines: lines)
  }

  enum InsertResult { case inserted, fullScreenApp, notAtPrompt, noTerminal }

  /// Replaces whatever is at the prompt of the current tab with `command`, without pressing Return.
  ///
  /// Refuses while a full-screen program (vim, less, htop) has the screen.
  func insertCommand(_ command: String) -> InsertResult {
    guard let tab = selectedTab else { return .noTerminal }
    let terminal = tab.terminalView.getTerminal()
    if terminal.isCurrentBufferAlternate { return .fullScreenApp }
    // Pagers like BusyBox less don't switch screens, so also check that the cursor is on a
    // shell prompt line. Typing into a pager or a running program would send it commands.
    guard Self.cursorIsAtPrompt(terminal) else { return .notAtPrompt }
    // Ctrl-E then Ctrl-U: go to the end of the line and clear it (bash, zsh, fish).
    tab.terminalView.send([0x05, 0x15])
    tab.terminalView.send(txt: command)
    return .inserted
  }

  /// Whether the text before the cursor ends a shell prompt, possibly followed by something the
  /// user already typed.
  ///
  /// Prompts look like "user@host:~$ ", "% " or "❯ ".
  nonisolated static func cursorIsAtPrompt(_ terminal: Terminal) -> Bool {
    let text = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
    let rows = text.components(separatedBy: "\n").dropLast()
    let cursor = terminal.getCursorLocation()
    // The screen is the last `terminal.rows` lines of the buffer.
    let index = rows.count - terminal.rows + cursor.y
    guard rows.indices.contains(index) else { return false }
    return lineLooksLikePrompt(String(rows[rows.startIndex + index].prefix(max(cursor.x, 0))))
  }

  nonisolated static func lineLooksLikePrompt(_ beforeCursor: String) -> Bool {
    let markers: Set<Character> = ["$", "#", "%", ">", "❯", "➜", "λ", "»"]
    let chars = Array(beforeCursor)
    // A marker followed by a space, near the start of the line (prompts are short).
    for i in chars.indices.prefix(120) where markers.contains(chars[i]) {
      if i + 1 < chars.count, chars[i + 1] == " " { return true }
      if i + 1 == chars.count, i > 0 { return true }
    }
    return false
  }

  /// Types text at the prompt of the current tab without pressing Return.
  func typeInTerminal(_ text: String) {
    selectedTab?.terminalView.send(txt: text)
  }

  // MARK: Coding agents

  /// What it takes to work with coding agents on the server.
  struct AgentAccess {
    let connection: SSHConnection
    /// The tmux that keeps agents running without a connection, or nil if they end with it.
    let tmux: TmuxServer?
    /// The address that the connection goes to.
    let address: String
  }

  /// The address of this connection, or of the last one.
  var currentAddress: String { address }

  /// The host's coding agents.
  ///
  /// Every access decodes JSON.
  var agents: HostAgents { host?.agents ?? HostAgents() }

  /// Changes what this device knows about the host's coding agents, and saves it.
  func updateAgents(_ change: (inout HostAgents) -> Void) {
    guard let host else { return }
    change(&host.agents)
    try? context.save()
  }

  /// Gives a coding agent the connection.
  ///
  /// - Returns: The connection, and the tmux on its server if the host's sessions are persistent.
  /// - Throws: `SSHClientError.connectionClosed` if there is no connection.
  func agentAccess() async throws -> AgentAccess {
    guard phase == .connected, let connection else { throw SSHClientError.connectionClosed }
    var tmux: TmuxServer?
    if host?.usesPersistentSessions == true { tmux = await findTmuxServer(over: connection) }
    guard self.connection === connection else { throw SSHClientError.connectionClosed }
    return AgentAccess(connection: connection, tmux: tmux?.forAgents, address: address)
  }

  /// Keeps the connection open for an agent, even when no terminal needs it any more.
  func attachAgent(_ id: UUID) { attachedAgents.insert(id) }

  /// Notes that an agent doesn't need the connection any more.
  ///
  /// If the terminals are gone as well, that's the end of it.
  func detachAgent(_ id: UUID) {
    guard attachedAgents.remove(id) != nil, attachedAgents.isEmpty else { return }
    guard let reason = reasonWithoutTerminal else { return }
    reasonWithoutTerminal = nil
    endIfNothingRuns(reason: reason)
  }

  /// Sets a channel aside for an agent, unless too many have one.
  ///
  /// - Parameter id: The agent's session. One that has a slot keeps it.
  /// - Returns: Whether it has a slot now.
  func takeAgentSlot(_ id: UUID) -> Bool {
    guard agentSlots.contains(id) || agentSlots.count < AgentSession.maxAttachedCount else {
      return false
    }
    agentSlots.insert(id)
    return true
  }

  func freeAgentSlot(_ id: UUID) { agentSlots.remove(id) }

  func hasAgentSlot(_ id: UUID) -> Bool { agentSlots.contains(id) }

  /// Looks for agents on the server again, and connects for that if necessary.
  ///
  /// `isLookingForAgents` says when it's done.
  func lookForAgents() async {
    guard phase == .connected, let connection else { return await connect(openTerminal: false) }
    refreshAgents(over: connection)
  }

  /// Looks for agents on the server, and stops those that nobody needs any more.
  ///
  /// - Parameter connection: The connection to do that on.
  private func refreshAgents(over connection: SSHConnection) {
    let address = address
    agentSearches += 1
    Task {
      defer { agentSearches -= 1 }
      if let programs = try? await connection.findPrograms(KnownAgent.programs) {
        // The host's settings may be about another server by now.
        guard self.connection === connection, address == host?.address else { return }
        updateAgents { $0.programs = programs }
      }
      let leftovers = agents.leftovers
        .filter { $0.address == address && !usedHolderIDs.contains($0.holderID) }
        .map(\.holderID)
      guard self.connection === connection, !leftovers.isEmpty else { return }
      // If that fails, they stay in the list for the next connection.
      guard (try? await connection.stopAgents(leftovers)) != nil else { return }
      updateAgents { $0.forgetLeftovers(leftovers) }
    }
  }

  // MARK: Tabs

  func newTab() {
    // Tabs that were kept on the server come first.
    guard !tabs.isEmpty else { return openTabs() }
    let tab = makeTab()
    tabs.append(tab)
    selectedTabID = tab.id
    openShellLater(in: tab)
  }

  /// Opens the first tabs on a connection that a task made without any, or is about to make.
  func openTabs() {
    wantsTerminal = true
    guard tabs.isEmpty, phase == .connected, let connection else { return }
    matchTabsToKeptSessions()
    whileOpening { [self] in
      do {
        showNotice(returned: try await openShells(in: tabs, over: connection))
      } catch {
        for tab in tabs where !tab.isRunning { noteFailure(error, in: tab) }
      }
    }
  }

  /// Closes a tab, but asks the user first if a program would end with it.
  ///
  /// It only asks about tabs in tmux: they're there for programs that must not end by accident.
  func requestClose(_ tab: ShellTab) async {
    // The user may have told Tern to forget a tab that is still on screen.
    guard let session = tab.tmuxSession,
      tab.shell?.tmux != nil || host?.keptTabs.hasStarted(session) == true
    else {
      close(tab)
      return
    }
    let request = closeRequests
    // Without an answer it's not safe to say that nothing runs in there.
    var occupant = tab.program.map(TerminalOccupant.program)
    let shell = tab.shell
    if let connection, let server = shell?.tmux {
      occupant = (try? await connection.tmuxOccupant(of: session, on: server)) ?? occupant
    }
    guard request == closeRequests, tabs.contains(where: { $0.id == tab.id }) else { return }
    // The answer is only about the shell that the tab had then.
    let isCurrent = tab.shell === shell
    let hasEnded = tab.tmuxSession == nil && !tab.isRunning
    if hasEnded || (occupant == .shell && isCurrent) {
      close(tab)
    } else {
      let consequence = KeptTabsText.closing(
        occupant,
        on: hostName,
        isInReach: shell?.tmux != nil && isCurrent
      )
      closingTab = ClosingTab(tab: tab, consequence: consequence)
    }
  }

  /// Forgets that the user wanted to close a tab, unless they already said yes.
  func dropCloseRequest() {
    closeRequests += 1
    closingTab = nil
  }

  /// Closes a tab and ends what runs in it.
  func close(_ tab: ShellTab) {
    let (shell, wasRunning) = (tab.shell, tab.isRunning)
    tab.detach()
    if let session = tab.tmuxSession { updateKeptTabs { $0.close(session, at: address) } }
    tabs.removeAll { $0.id == tab.id }
    if selectedTabID == tab.id { selectedTabID = tabs.last?.id }
    guard !tabs.isEmpty else {
      let reason = "All tabs closed."
      if attachedAgents.isEmpty {
        endSession(reason: reason, leaving: shell)
      } else {
        endClosedTabs(leaving: shell)
        reasonWithoutTerminal = reason
      }
      return
    }
    endClosedTabs(leaving: shell)
    if wasRunning { endIfNothingRuns(reason: "The shell closed.") }
  }

  /// Adds the tabs that were kept on the server and aren't here yet, or a new one if there are no
  /// tabs at all.
  ///
  /// If the host's address is new, only `findTmuxServer` finds out which tabs are there. Those that
  /// aren't leave, and come back together with their address. What was opened in their place goes
  /// then, once its shell has ended.
  private func matchTabsToKeptSessions() {
    let kept = host?.keptTabs ?? KeptTabs()
    let sessions = kept.sessions(at: address)
    if kept.address == address {
      let selected = selectedTab
      tabs.removeAll { tab in
        if let session = tab.tmuxSession { return !sessions.contains(session) }
        return !sessions.isEmpty && (tab.address.map { $0 != address } ?? false)
      }
      if tabs.isEmpty, sessions.isEmpty, let selected {
        selected.tmuxSession = nil
        tabs = [selected]
      }
    }
    let present = Set(tabs.compactMap(\.tmuxSession))
    for session in sessions where !present.contains(session) {
      // The one that was there while Tern looked.
      if let blank = tabs.first(where: { $0.tmuxSession == nil && $0.reader == nil }) {
        blank.tmuxSession = session
      } else {
        tabs.append(makeTab(tmuxSession: session))
      }
    }
    if tabs.isEmpty { tabs = [makeTab()] }
    if !tabs.contains(where: { $0.id == selectedTabID }) { selectedTabID = tabs.first?.id }
    if sessions.isEmpty, let reasonForNewTab { selectedTab?.reason = reasonForNewTab }
    reasonForNewTab = nil
  }

  private func makeTab(tmuxSession: String? = nil) -> ShellTab {
    let tab = ShellTab(title: hostName, tmuxSession: tmuxSession)
    tab.session = self
    return tab
  }

  private func openShellLater(in tab: ShellTab) {
    guard phase == .connected, let connection else { return }
    whileOpening { [self] in
      await ending?.value
      guard isOpen(tab, on: connection) else { return }
      do {
        _ = try await openShell(in: tab, over: connection)
      } catch {
        noteFailure(error, in: tab)
      }
    }
  }

  /// Opens tabs in the background, and doesn't let the session end for want of a shell meanwhile.
  ///
  /// - Parameter open: Opens them, and returns once each has a shell or couldn't get one.
  private func whileOpening(_ open: @escaping () async -> Void) {
    openingCount += 1
    Task {
      await open()
      openingCount -= 1
      guard openingCount == 0, let endReason else { return }
      self.endReason = nil
      endIfNothingRuns(reason: endReason)
    }
  }

  private func noteFailure(_ error: Error, in tab: ShellTab) {
    tab.note("couldn't open a shell: \(error.localizedDescription)")
  }

  /// Opens a shell in every tab, all at the same time.
  ///
  /// Servers limit how many there can be on a connection, usually to 10. So if only some of them
  /// open, it says what happened in the tabs that stay without. The selected tab goes first.
  ///
  /// - Parameters:
  ///   - tabs: The tabs that need a shell. Those that turn out to be on the server join them.
  ///   - connection: The connection to open the shells on.
  /// - Returns: How many tabs had kept their shell.
  /// - Throws: The first error, if no tab got a shell, the connection ended or this task was
  ///   cancelled.
  private func openShells(in tabs: [ShellTab], over connection: SSHConnection) async throws -> Int {
    guard !tabs.isEmpty else { return 0 }
    await ending?.value
    // If they all waited for this, they'd go on in any order.
    _ = await findTmuxServer(over: connection)
    guard self.connection === connection else { return 0 }
    // Others may have come meanwhile, which are opened already.
    let others = self.tabs.filter { tab in !tabs.contains { $0 === tab } }
    matchTabsToKeptSessions()
    let tabs = self.tabs.filter { tab in !others.contains { $0 === tab } }
    let selected = selectedTab
    // Tasks on the main actor start in this order, and Rust asks for channels in the order of the
    // calls, at least for the first ten.
    let ordered = tabs.filter { $0 === selected } + tabs.filter { $0 !== selected }
    var returned = 0
    var failures: [(tab: ShellTab, error: Error)] = []
    await withTaskGroup(of: (ShellTab, Result<Bool, Error>).self) { group in
      for tab in ordered {
        group.addTask { @MainActor in
          do {
            return (tab, .success(try await self.openShell(in: tab, over: connection)))
          } catch {
            return (tab, .failure(error))
          }
        }
      }
      for await (tab, result) in group {
        switch result {
        case .success(let isReturning): returned += isReturning ? 1 : 0
        case .failure(let error): failures.append((tab, error))
        }
      }
    }
    if let error = failures.first?.error,
      failures.count == tabs.count || !connection.isActive || Task.isCancelled
    {
      throw error
    }
    // Disconnected meanwhile.
    guard self.connection === connection else { return 0 }
    for (tab, error) in failures { noteFailure(error, in: tab) }
    return returned
  }

  /// Gives the user a terminal again on a connection that only stayed for coding agents.
  func reopenTerminal() {
    guard phase == .connected else { return }
    reasonWithoutTerminal = nil
    guard let tab = selectedTab else { return openTabs() }
    openShellLater(in: tab)
  }

  /// Opens a shell in a tab, in tmux if possible.
  ///
  /// - Parameters:
  ///   - tab: The tab that needs a shell.
  ///   - connection: The connection to open it on.
  /// - Returns: Whether it's the shell that the tab had before.
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server refuses or the connection ends, or a `NetworkTransport.Failure` if the network fails.
  private func openShell(in tab: ShellTab, over connection: SSHConnection) async throws -> Bool {
    let server = await findTmuxServer(over: connection)
    guard isOpen(tab, on: connection) else { return false }
    tab.scrollbackLines = scrollbackLimit().rawValue
    var note: String?
    if let server {
      switch try await openTmuxShell(in: tab, on: server, over: connection) {
      case .opened(let isReturning): return isReturning
      case .unavailable(let reason): note = reason
      }
    } else if let session = tab.tmuxSession, host?.keptTabs.hasStarted(session) == true {
      note = "tmux isn't available, so this is a new shell"
    }
    let (columns, rows) = (tab.columns, tab.rows)
    let shell = try await connection.openShell(columns: columns, rows: rows)
    // Closed or disconnected while the shell was opening.
    guard isOpen(tab, on: connection) else {
      shell.close()
      return false
    }
    reasonWithoutTerminal = nil
    tab.attach(shell, as: .new(note: note)) { [weak self, weak tab] status in
      guard let self, let tab else { return }
      shellExited(tab, status: status)
    }
    // The keyboard may have come up meanwhile.
    if tab.columns != columns || tab.rows != rows {
      shell.resize(columns: tab.columns, rows: tab.rows)
    }
    return false
  }

  private func isOpen(_ tab: ShellTab, on connection: SSHConnection) -> Bool {
    self.connection === connection && tabs.contains { $0.id == tab.id }
  }

  private func showNotice(returned: Int) {
    guard let text = KeptTabsText.reconnected(kept: returned, of: tabs.count) else { return }
    let notice = Notice(text: text)
    self.notice = notice
    Task {
      try? await Task.sleep(for: .seconds(4))
      if self.notice == notice { self.notice = nil }
    }
  }

  // MARK: Tabs in tmux

  /// The saved host, or nil once it was deleted.
  ///
  /// May fetch from the store.
  private var host: HostRecord? {
    if let host: HostRecord = context.registeredModel(for: hostID) {
      return host.isDeleted ? nil : host
    }
    let id = hostID
    let descriptor = FetchDescriptor<HostRecord>(
      predicate: #Predicate { $0.persistentModelID == id }
    )
    return try? context.fetch(descriptor).first
  }

  /// How many tabs run on in tmux without a connection.
  var keptTabCount: Int {
    guard !tabs.isEmpty else { return host.map { $0.keptTabs.count(at: $0.address) } ?? 0 }
    return tabs.count { $0.keepsRunning && $0.tmuxSession != nil }
  }

  /// The tmux that new tabs run in, or nil if they end with the connection.
  var tmuxForNewTabs: TmuxProgram? {
    host?.usesPersistentSessions == true && !isTmuxFailing ? tmux : nil
  }

  /// The tmux on this connection's server, or else the one that was there the last time.
  ///
  /// The host's settings may be about another server by now.
  private var tmux: TmuxProgram? {
    guard let host else { return nil }
    let detection = tmuxDetection ?? host.tmuxDetection
    return TmuxAvailability(detection, customPath: host.tmuxPath).program
  }

  private func updateKeptTabs(_ change: (inout KeptTabs) -> Void) {
    guard let host else { return }
    change(&host.keptTabs)
    try? context.save()
  }

  /// A look for tmux on a connection, and for the host's tabs there.
  private struct TmuxSearch {
    var connection: ObjectIdentifier
    var path: String
    var task: Task<TmuxServer?, Never>
  }

  /// Finds Tern's tmux server on a connection.
  ///
  /// It only looks once, and then also finds out which tabs are there.
  ///
  /// - Parameter connection: The connection to look on.
  /// - Returns: The server, or nil if there's no use for it, no tmux or no answer.
  private func findTmuxServer(over connection: SSHConnection) async -> TmuxServer? {
    guard let host, host.usesPersistentSessions || !host.keptTabs.isEmpty else { return nil }
    let (id, path) = (ObjectIdentifier(connection), host.tmuxPath)
    if let tmuxSearch, tmuxSearch.connection == id, tmuxSearch.path == path {
      return await tmuxSearch.task.value
    }
    let task = Task { () -> TmuxServer? in
      await lookForTmux(customPath: path, over: connection)
      if let tmux {
        let server = TmuxServer(path: tmux.path, socket: tmuxSocket)
        if await lookForTabs(on: server, over: connection) { return server }
      }
      if self.connection === connection { isTmuxFailing = true }
      return nil
    }
    tmuxSearch = TmuxSearch(connection: id, path: path, task: task)
    return await task.value
  }

  /// Looks for tmux on the server.
  ///
  /// If that fails, what was found before still counts.
  ///
  /// - Parameters:
  ///   - customPath: The path from the host's settings, or empty if there is none.
  ///   - connection: The connection to look on.
  private func lookForTmux(customPath: String, over connection: SSHConnection) async {
    // The shells wait for this, so a server that never answers doesn't get as long again.
    let limit = host?.tmuxDetection?.isInconclusive == true ? 2 : 10
    let detection = try? await connection.findTmux(customPath: customPath, limit: .seconds(limit))
    // Meanwhile there may be another connection, to another server.
    guard let detection, self.connection === connection, let host else { return }
    if !detection.isInconclusive { tmuxDetection = detection }
    // The host's settings may be about another server or user by now.
    guard address == host.address, !detection.isInconclusive || host.tmux == .notChecked
    else { return }
    host.tmuxDetection = detection
    try? context.save()
  }

  /// Finds out which of the host's tabs are on this server, if its address is another than the last
  /// time.
  ///
  /// - Parameters:
  ///   - server: Tern's tmux server there.
  ///   - connection: The connection to ask on.
  /// - Returns: Whether that's known now.
  private func lookForTabs(on server: TmuxServer, over connection: SSHConnection) async -> Bool {
    guard let kept = host?.keptTabs, kept.address != address else { return true }
    var found: Set<String> = []
    if !kept.isEmpty {
      guard let sessions = try? await connection.tmuxSessions(on: server) else { return false }
      found = sessions
    }
    guard self.connection === connection else { return false }
    updateKeptTabs { tabs in
      let (last, expected) = (tabs.address, tabs.count(at: address))
      tabs.arrive(at: address, finding: found)
      if expected > 0 {
        reasonForNewTab = Self.endedSession
      } else if let last, tabs.count(at: last) > 0 {
        reasonForNewTab = "your tabs aren't at this address"
      }
    }
    return true
  }

  private enum TmuxOpening {
    case opened(isReturning: Bool)
    /// The tab needs a plain shell, with a note about why unless nobody expects tmux.
    case unavailable(String?)
  }

  private func openTmuxShell(
    in tab: ShellTab,
    on server: TmuxServer,
    over connection: SSHConnection
  ) async throws -> TmuxOpening {
    guard let host else { return .unavailable(nil) }
    let hadSession = tab.tmuxSession.map(host.keptTabs.hasStarted) ?? false
    // The user may expect another shell than a new one.
    let reason = hadSession ? Self.endedSession : tab.reason
    let note = reason.map { "\($0), so this is a new shell" }
    if !host.usesPersistentSessions {
      // Tabs that already run in tmux stay there, and no new ones come in.
      guard let session = tab.tmuxSession else { return .unavailable(note) }
      let isThere = try? await connection.tmuxSessions(on: server).contains(session)
      // Closed meanwhile, and then it mustn't be added again.
      guard isOpen(tab, on: connection) else { return .opened(isReturning: false) }
      switch isThere {
      case true?: break
      case false?:
        forgetSession(of: tab)
        return .unavailable(note)
      case nil:
        guard connection.isActive else { throw SSHClientError.connectionClosed }
        return .unavailable("tmux doesn't answer, so this is a new shell")
      }
    }
    let session = tab.tmuxSession ?? TmuxServer.newSessionName()
    tab.tmuxSession = session
    updateKeptTabs { $0.add(session, at: address) }

    // The setting may have changed since the look for tmux.
    var server = server
    server.historyLines = tab.scrollbackLines
    let shell: SSHChannel
    do {
      shell = try await connection.openTmux(
        session: session,
        on: server,
        columns: tab.columns,
        rows: tab.rows
      )
    } catch let error where connection.isActive && !Task.isCancelled {
      // A shell without tmux is better than none. The session may still be there or come up late,
      // so a new one is ended, and an old one gets another chance the next time.
      if !hadSession, isOpen(tab, on: connection) {
        tab.tmuxSession = nil
        updateKeptTabs { $0.close(session, at: address) }
      }
      let failure = (error as? SSHClientError)?.tmuxSummary
      if failure != nil, self.connection === connection { isTmuxFailing = true }
      // Closed or disconnected meanwhile, so nobody needs another shell.
      guard isOpen(tab, on: connection) else { return .opened(isReturning: false) }
      return .unavailable(
        "\(failure ?? "tmux didn't start"), so this shell ends with the connection"
      )
    }
    updateKeptTabs { $0.markStarted(session) }
    guard isOpen(tab, on: connection) else {
      if tabs.contains(where: { $0.id == tab.id }) {
        shell.close()
      } else {
        // Closed before its session was there to be ended.
        updateKeptTabs { $0.close(session, at: address) }
        endClosedTabs(leaving: shell)
      }
      return .opened(isReturning: false)
    }
    isTmuxFailing = false
    reasonWithoutTerminal = nil
    let isReturning = shell.isReturning
    tab.attach(shell, as: isReturning ? .returning : .new(note: note)) {
      [weak self, weak tab, weak shell] (_) in
      guard let self, let tab, let shell else { return }
      Task { await self.tmuxLetGo(of: tab, shell: shell, over: connection) }
    }
    // The size may have changed meanwhile.
    shell.resize(columns: tab.columns, rows: tab.rows)
    return .opened(isReturning: isReturning)
  }

  /// Finds out why tmux let go of a tab: usually its shell has exited, but something on the server
  /// may just have detached it.
  ///
  /// - Parameters:
  ///   - tab: The tab that tmux let go of.
  ///   - shell: The shell that the tab showed. If it has another by now, nothing happens.
  ///   - connection: The connection that the shell was on.
  private func tmuxLetGo(
    of tab: ShellTab,
    shell: SSHChannel,
    over connection: SSHConnection
  ) async {
    guard self.connection === connection, tab.shell === shell else { return }
    if isOpen(tab, on: connection), let session = tab.tmuxSession, let server = shell.tmux {
      let isThere = try? await connection.tmuxSessions(on: server).contains(session)
      guard isOpen(tab, on: connection), tab.shell === shell else { return }
      if isThere == true {
        // Not over and over, in case it's something that does this every time.
        if ContinuousClock.now - tab.shownSince > .seconds(5) {
          tab.detach()
          openShellLater(in: tab)
          return
        }
      } else if isThere == false {
        forgetSession(of: tab)
      }
    }
    shellExited(tab, status: nil)
  }

  private func forgetSession(of tab: ShellTab) {
    guard let session = tab.tmuxSession else { return }
    tab.tmuxSession = nil
    updateKeptTabs { $0.remove(session) }
  }

  /// Ends the sessions of closed tabs, if there are any.
  ///
  /// Those that it doesn't get to are ended at the next connection. A tmux client goes in turn,
  /// like everything else that starts or ends.
  ///
  /// - Parameter shell: What ran in a tab that was closed just now, or nil if there's nothing to
  ///   close.
  private func endClosedTabs(leaving shell: SSHChannel? = nil) {
    let client = shell?.tmux == nil ? nil : shell
    if client == nil { shell?.close() }
    guard let connection else {
      client?.close()
      return
    }
    let address = address
    let closed = host?.keptTabs.closed.map(\.session) ?? []
    guard !closed.isEmpty || client != nil else { return }
    cleanup = Task { [ending, cleanup] in
      await ending?.value
      var server = client?.tmux
      if server == nil { server = await findTmuxServer(over: connection) }
      var ended: Set<String>?
      if let server {
        ended = try? await connection.endTmux(sessions: closed, on: server, leaving: client)
      }
      if let ended, !closed.isEmpty {
        updateKeptTabs { $0.forget(closed, ended: ended, at: address) }
      }
      await cleanup?.value
    }
  }

  /// Lets go of the connection, and closes it once it has ended the tabs that were closed on it.
  ///
  /// A tab that is starting in tmux gets to finish that as well. Those that wait for their turn
  /// don't start any more.
  private func leaveConnection() {
    guard let connection else { return }
    self.connection = nil
    guard cleanup != nil || isBusy || openingCount > 0 else {
      connection.close()
      return
    }
    endingConnection = connection
    ending = Task { [ending, cleanup] in
      await connection.finishTmux()
      await ending?.value
      await cleanup?.value
      connection.close()
      _ = await connection.waitUntilClosed()
    }
    cleanup = nil
  }

  // MARK: Endings

  private func shellExited(_ tab: ShellTab, status: Int?) {
    guard tab.isRunning else { return }
    tab.detach()
    guard phase == .connected else { return }
    tab.note(status.map { "process exited with status \($0)" } ?? "shell closed")
    endIfNothingRuns(
      reason: status.map { "The shell exited with status \($0)." } ?? "The shell closed."
    )
  }

  /// Ends the session if no tab has a shell, or later, if none of those that are opening gets one.
  ///
  /// - Parameter reason: Why it ends, for the user.
  private func endIfNothingRuns(reason: String) {
    guard phase == .connected, !tabs.contains(where: \.isRunning) else { return }
    if openingCount > 0 {
      endReason = reason
    } else if !attachedAgents.isEmpty {
      reasonWithoutTerminal = reason
    } else {
      endSession(reason: reason)
    }
  }

  private func endSession(reason: String, leaving shell: SSHChannel? = nil) {
    generation += 1
    endClosedTabs(leaving: shell)
    leaveConnection()
    for tab in tabs { tab.detach() }
    phase = tabs.isEmpty ? .idle : .disconnected(reason)
  }

  private func connectionClosed(error: Error?, attempt: Int) {
    guard attempt == generation, phase == .connected else { return }
    leaveConnection()
    detachRunningTabs()
    phase = .lost(error?.localizedDescription ?? "The connection was lost.")
  }

  /// Lets go of the shells that went away with the connection, and says so in their tabs.
  private func detachRunningTabs() {
    for tab in tabs where tab.isRunning {
      tab.detach()
      tab.note("disconnected")
    }
  }

  // MARK: Host keys

  private func verify(
    _ key: PresentedHostKey,
    identity: String,
    address: String,
    attempt: Int
  ) async throws {
    // Disconnected before the key arrived.
    guard attempt == generation else { throw HostKeyError.rejected }
    let stored = knownKeys(for: identity).map(\.presentedKey)
    switch HostKeyTrust.evaluate(presented: key, stored: stored) {
    case .trusted:
      return
    case .changed(let old):
      throw HostKeyError.mismatch(stored: old, presented: key)
    case .unknown:
      phase = .connecting("Waiting for you to check the host key…")
      try await withCheckedThrowingContinuation { continuation in
        hostKeyPrompt = HostKeyPrompt(
          hostName: hostName,
          address: address,
          key: key,
          continuation: continuation
        )
      }
      context.insert(KnownHostRecord(identity: identity, key: key))
      try? context.save()
      // Disconnected right after the answer.
      guard attempt == generation else { throw HostKeyError.rejected }
      phase = .connecting("Signing in…")
    }
  }

  func answerHostKeyPrompt(trust: Bool) {
    guard let prompt = hostKeyPrompt else { return }
    hostKeyPrompt = nil
    if trust {
      prompt.continuation.resume()
    } else {
      prompt.continuation.resume(throwing: HostKeyError.rejected)
    }
  }

  /// After the user confirms a legitimate key change: forget what was known of the server, trust
  /// the new key, reconnect.
  func replaceHostKey(_ change: HostKeyChange) async {
    for record in knownKeys(for: change.identity) { context.delete(record) }
    context.insert(KnownHostRecord(identity: change.identity, key: change.presented))
    try? context.save()
    hostKeyChange = nil
    await connect()
  }

  private func knownKeys(for identity: String) -> [KnownHostRecord] {
    let descriptor = FetchDescriptor<KnownHostRecord>(
      predicate: #Predicate { $0.identity == identity }
    )
    return (try? context.fetch(descriptor)) ?? []
  }

  /// The host's own key, else the default one.
  private func signInIdentity(for host: HostRecord) -> IdentityRecord? {
    if let identity = host.identity { return identity }
    let identities = (try? context.fetch(FetchDescriptor<IdentityRecord>())) ?? []
    return identities.first { $0.isDefault && $0.isAllowed }
  }
}
