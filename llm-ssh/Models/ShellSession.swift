import Foundation
import Observation
import SwiftData
import SwiftTerm

#if canImport(UIKit)
  import UIKit
#else
  import AppKit
#endif

/// One terminal tab: a shell channel plus the SwiftTerm view that renders it.
///
/// The tab owns its view, so the screen and scrollback survive navigating away and back.
@Observable
final class ShellTab: Identifiable {
  let id = UUID()
  var title: String
  private(set) var isRunning = false

  @ObservationIgnored let terminalView: SwiftTerm.TerminalView
  @ObservationIgnored fileprivate var shell: SSHChannel?
  /// Feeds the shell's output to the view, and ends after the last of it.
  ///
  /// Nil until the first shell.
  @ObservationIgnored fileprivate var reader: Task<Void, Never>?
  @ObservationIgnored fileprivate weak var session: ShellSession?

  init(title: String) {
    self.title = title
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

  /// Starts showing a shell.
  ///
  /// `onExit` runs after its last output, unless the connection went away.
  fileprivate func attach(_ shell: SSHChannel, onExit: @escaping (Int?) -> Void) {
    if reader != nil { startOver() }
    self.shell = shell
    isRunning = true
    // One chunk at a time: the server only sends more once this much is on screen, so Ctrl-C
    // works right away even in the middle of a flood.
    reader = Task { [weak self] in
      while let event = await shell.read() {
        // Detached meanwhile, and maybe showing another shell already.
        guard let self, self.shell === shell else { return }
        switch event {
        case .output(let bytes):
          receive(bytes)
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

  /// Shows where a new shell starts, below the output of the one before.
  private func startOver() {
    // A program that was cut off had no chance to clean up. Leave its full screen, or the new
    // shell would start in there, and stop reporting touches, focus and pastes to it.
    if terminalView.getTerminal().isCurrentBufferAlternate {
      terminalView.feed(text: "\u{1B}[?1049l")
    }
    terminalView.feed(text: "\u{1B}[?1000;1004;2004l\u{1B}[!p")
    note("new shell")
  }

  func receive(_ bytes: [UInt8]) {
    terminalView.feed(byteArray: bytes[...])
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
    shell?.write(data)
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
    didSet { onPhaseChange?() }
  }
  private(set) var tabs: [ShellTab] = []
  var selectedTabID: UUID?
  private(set) var keyExchange: KeyExchange?
  private(set) var serverBanner: String?
  private(set) var hostKeyFingerprint: String?
  var hostKeyPrompt: HostKeyPrompt?
  var hostKeyChange: HostKeyChange?

  /// Runs after every change of `phase`, also in the background, where views don't update.
  @ObservationIgnored var onPhaseChange: (() -> Void)?
  @ObservationIgnored private var connection: SSHConnection?
  /// Bumped on every connect or disconnect, so stale callbacks do nothing.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private let context: ModelContext

  init(host: HostRecord, context: ModelContext) {
    hostID = host.persistentModelID
    hostName = host.name
    self.context = context
  }

  var isBusy: Bool {
    if case .connecting = phase { return true }
    return false
  }

  var isLive: Bool { phase == .connected || isBusy }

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
    hostKeyChange = nil
    remoteShell = nil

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
      if tabs.isEmpty && openTerminal { tabs = [makeTab()] }
      for tab in tabs { try await openShell(in: tab, over: connection) }
      // Disconnected just as the last shell opened.
      guard attempt == generation else { return }
      if selectedTabID == nil { selectedTabID = tabs.first?.id }
      phase = .connected
      // Only now: the end of a connection that isn't up yet would go unnoticed.
      watch(connection, attempt: attempt)
    } catch {
      guard attempt == generation else { return }
      // This attempt is over. Its host key check may only get to run now, and mustn't ask any more.
      generation += 1
      connection?.close()
      connection = nil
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
    connection?.close()
    connection = nil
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

  /// Single-quotes a string for sh, bash, zsh and fish.
  nonisolated static func shellQuote(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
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

  // MARK: Tabs

  func newTab() {
    let tab = makeTab()
    tabs.append(tab)
    selectedTabID = tab.id
    guard phase == .connected, let connection else { return }
    Task {
      do {
        try await openShell(in: tab, over: connection)
      } catch {
        tab.note("couldn't open a shell: \(error.localizedDescription)")
      }
    }
  }

  func close(_ tab: ShellTab) {
    tab.shell?.close()
    tabs.removeAll { $0.id == tab.id }
    if selectedTabID == tab.id { selectedTabID = tabs.last?.id }
    if tabs.isEmpty { endSession(reason: "All tabs closed.") }
  }

  private func makeTab() -> ShellTab {
    let tab = ShellTab(title: hostName)
    tab.session = self
    return tab
  }

  private func openShell(in tab: ShellTab, over connection: SSHConnection) async throws {
    let (columns, rows) = (tab.columns, tab.rows)
    let shell = try await connection.openShell(columns: columns, rows: rows)
    // Closed or disconnected while the shell was opening.
    guard self.connection === connection, tabs.contains(where: { $0.id == tab.id }) else {
      shell.close()
      return
    }
    tab.attach(shell) { [weak self, weak tab] status in
      guard let self, let tab else { return }
      shellExited(tab, status: status)
    }
    // The keyboard may have come up meanwhile.
    if tab.columns != columns || tab.rows != rows {
      shell.resize(columns: tab.columns, rows: tab.rows)
    }
  }

  private func shellExited(_ tab: ShellTab, status: Int?) {
    guard tab.isRunning else { return }
    tab.detach()
    guard phase == .connected else { return }
    tab.note(status.map { "process exited with status \($0)" } ?? "shell closed")
    if !tabs.contains(where: \.isRunning) {
      endSession(
        reason: status.map { "The shell exited with status \($0)." } ?? "The shell closed."
      )
    }
  }

  private func endSession(reason: String) {
    generation += 1
    connection?.close()
    connection = nil
    for tab in tabs { tab.detach() }
    phase = tabs.isEmpty ? .idle : .disconnected(reason)
  }

  private func connectionClosed(error: Error?, attempt: Int) {
    guard attempt == generation, phase == .connected else { return }
    connection = nil
    let reason = error?.localizedDescription ?? "The connection was lost."
    for tab in tabs where tab.isRunning {
      tab.detach()
      tab.note("disconnected")
    }
    phase = .lost(reason)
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
