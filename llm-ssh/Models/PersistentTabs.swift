import Foundation

/// The tabs of a host that run in tmux, as this device remembers them.
///
/// Tern only touches sessions that are listed here, so tabs that another device opened are safe.
nonisolated struct KeptTabs: Codable, Equatable {
  struct Tab: Codable, Equatable {
    /// The name of the tmux session, which no other session has, on any server.
    var session: String
    /// Where the session was seen last, or where Tern was about to make it.
    var address: String
    /// Whether the session was ever there.
    ///
    /// The tab is saved before its session is made. Otherwise a connection that drops in between
    /// would leave a session behind that nobody knows.
    var hasStarted = false
  }

  /// The open tabs, in the order they were opened, at any address.
  private(set) var open: [Tab] = []
  /// Sessions of closed tabs that may still have to be ended on the server.
  private(set) var closed: [Tab] = []
  /// Where Tern last looked for the sessions.
  ///
  /// The host's address may be another by now, which can be a new name for the same server or
  /// another server.
  private(set) var address: String?

  var isEmpty: Bool { open.isEmpty && closed.isEmpty }

  /// How many tabs run on, as far as is known, wherever that is.
  var count: Int { open.count(where: \.hasStarted) }

  /// How many tabs run on at an address, as far as is known.
  func count(at address: String) -> Int {
    open.count { $0.address == address && $0.hasStarted }
  }

  /// How many tabs run on at each address, as far as is known.
  var countsByAddress: [(address: String, count: Int)] {
    open.filter(\.hasStarted).reduce(into: []) { counts, tab in
      if let index = counts.firstIndex(where: { $0.address == tab.address }) {
        counts[index].count += 1
      } else {
        counts.append((tab.address, 1))
      }
    }
  }

  /// The sessions to open at an address.
  func sessions(at address: String) -> [String] {
    open.filter { $0.address == address }.map(\.session)
  }

  func hasStarted(_ session: String) -> Bool {
    open.contains { $0.session == session && $0.hasStarted }
  }

  /// Notes that Tern looked for the sessions at an address where it wasn't the last time.
  ///
  /// Those that the server there has come along, and those that it should have but doesn't are
  /// gone. The others stay where they were, since this may be another server.
  ///
  /// - Parameters:
  ///   - address: Where Tern looked.
  ///   - found: All sessions on the server there.
  mutating func arrive(at address: String, finding found: Set<String>) {
    func relocated(_ tabs: [Tab]) -> [Tab] {
      tabs.compactMap { tab in
        guard found.contains(tab.session) else { return tab.address == address ? nil : tab }
        return Tab(session: tab.session, address: address, hasStarted: true)
      }
    }
    open = relocated(open)
    closed = relocated(closed)
    self.address = address
  }

  /// Adds a tab whose session is about to be made, unless it's in here already.
  ///
  /// - Parameters:
  ///   - session: The name of the session.
  ///   - address: Where Tern is about to make it.
  mutating func add(_ session: String, at address: String) {
    guard !open.contains(where: { $0.session == session }) else { return }
    open.append(Tab(session: session, address: address))
  }

  mutating func markStarted(_ session: String) {
    guard let index = open.firstIndex(where: { $0.session == session }) else { return }
    open[index].hasStarted = true
  }

  /// Forgets a session that has ended, or never started.
  mutating func remove(_ session: String) {
    open.removeAll { $0.session == session }
  }

  /// Notes that a session has to end, now or at the next connection.
  ///
  /// - Parameters:
  ///   - session: The name of the session.
  ///   - address: Where it is if it isn't in here any more.
  mutating func close(_ session: String, at address: String) {
    let tab = open.first { $0.session == session } ?? Tab(session: session, address: address)
    remove(session)
    if !closed.contains(where: { $0.session == session }) { closed.append(tab) }
  }

  /// Forgets closed tabs once the server at an address has been told to end their sessions.
  ///
  /// - Parameters:
  ///   - sessions: Those that it was told to end.
  ///   - ended: Those that were there. Others may still run at the address where they were seen.
  ///   - address: Where the server is.
  mutating func forget(_ sessions: [String], ended: Set<String>, at address: String) {
    closed.removeAll {
      sessions.contains($0.session) && (ended.contains($0.session) || $0.address == address)
    }
  }

  /// Forgets all tabs at some addresses, without ending them.
  mutating func forgetTabs(at addresses: Set<String>) {
    open.removeAll { addresses.contains($0.address) }
    closed.removeAll { addresses.contains($0.address) }
  }
}

extension HostRecord {
  /// The host's tabs that run in tmux, as this device remembers them.
  ///
  /// Every access decodes JSON, so read it once if you need it more than once.
  var keptTabs: KeptTabs {
    get { (try? JSONDecoder().decode(KeptTabs.self, from: keptTabsData)) ?? KeptTabs() }
    set {
      guard newValue != keptTabs, let data = try? JSONEncoder().encode(newValue) else { return }
      keptTabsData = data
    }
  }

  /// What the last look for tmux found, or nil if nobody looked yet.
  ///
  /// Every access decodes JSON.
  var tmuxDetection: TmuxDetection? {
    get { try? JSONDecoder().decode(TmuxDetection.self, from: tmuxDetectionData) }
    set {
      guard newValue != tmuxDetection else { return }
      tmuxDetectionData = newValue.flatMap { try? JSONEncoder().encode($0) } ?? Data()
    }
  }

  /// Whether tabs on the host can run in tmux, going by the last look for it.
  ///
  /// Every access decodes `tmuxDetection`.
  var tmux: TmuxAvailability { TmuxAvailability(tmuxDetection, customPath: tmuxPath) }
}

/// A line under the setting for persistent sessions in the host editor.
struct PersistenceNote: Equatable {
  enum Tone { case plain, good, bad }

  var text: String
  var tone = Tone.plain

  /// Explains what tabs on a host do with the settings as they are.
  ///
  /// - Parameters:
  ///   - isOn: Whether the setting is on.
  ///   - tmux: Whether tabs on the host can run in tmux.
  ///   - customPath: The path to tmux in the settings, or empty if there is none.
  ///   - foundPath: Where Tern found a tmux by itself, or nil if it hasn't.
  ///   - host: What to call the host.
  ///   - keptTabs: How many tabs run in tmux at the host's address.
  ///   - elsewhere: How many do at other addresses that it had before.
  /// - Returns: The notes, in the order to show them.
  static func notes(
    isOn: Bool,
    tmux: TmuxAvailability,
    customPath: String,
    foundPath: String?,
    host: String,
    keptTabs: Int,
    elsewhere: [(address: String, count: Int)] = []
  ) -> [PersistenceNote] {
    if !elsewhere.isEmpty {
      let here = notes(
        isOn: isOn,
        tmux: tmux,
        customPath: customPath,
        foundPath: foundPath,
        host: host,
        keptTabs: keptTabs
      )
      return here
        + elsewhere.compactMap { place in
          KeptTabsText.running(kept: place.count, of: place.count)
            .map { Self(text: "\($0) at \(place.address).") }
        }
    }
    if !isOn, tmux.allowsPersistentSessions {
      let kept: String? =
        switch keptTabs {
        case ...0: nil
        case 1: "The tab already running on \(host) stays until you close it."
        default: "The \(keptTabs) tabs already running on \(host) stay until you close them."
        }
      let new = "New tabs end when the connection does."
      return [Self(text: [new, kept].compactMap(\.self).joined(separator: " "))]
    }
    let goBack = foundPath.map { "Clear the path to go back to \($0)." }
    switch tmux {
    case .notChecked:
      return [
        Self(
          text: """
            Used if the server has tmux. Tern checks when it connects or when you test the \
            connection.
            """
        )
      ]
    case .unknown:
      return [
        Self(
          text: """
            Tern couldn't look for tmux on \(host), so tabs end when the connection does. This can \
            happen with csh or tcsh as the login shell.
            """
        )
      ]
    case .available(let program) where !customPath.isEmpty:
      return [Self(text: "Found \(program.label).", tone: .good)]
        + [Self(text: goBack ?? "Clear the path to let Tern look for tmux.")]
    case .available:
      return [
        Self(
          text: """
            Tabs keep running on the server when the connection drops or Tern closes. Closing a \
            tab ends its session.
            """
        ),
        Self(
          text: """
            Tern keeps its sessions apart from your own tmux sessions. Leave the path empty to use \
            the one it found.
            """
        ),
      ]
    case .missing:
      return [
        Self(
          text: """
            \(host) doesn't have tmux, so tabs end when the connection does. Install it, or enter \
            its path if it's somewhere unusual.
            """
        )
      ]
    case .tooOld(let program):
      return [
        Self(
          text: """
            \(host) has \(program.label), and Tern needs \(TmuxProgram.oldestVersion) or newer, so \
            tabs end when the connection does.
            """
        ),
        Self(
          text: (customPath.isEmpty ? nil : goBack)
            ?? "Update it, or enter the path of a newer one."
        ),
      ]
    case .wrongPath:
      return [
        Self(text: "There's no tmux at \(customPath).", tone: .bad),
        Self(text: "Until you fix the path, tabs end when the connection does."),
      ]
    }
  }
}

/// What the app says about tabs that run on without a connection.
enum KeptTabsText {
  /// Returns a number of tabs in words, such as "1 tab" or "2 tabs".
  static func count(_ tabs: Int) -> String { tabs == 1 ? "1 tab" : "\(tabs) tabs" }

  /// Who keeps running, as in "Your 2 tabs keep running".
  ///
  /// - Parameters:
  ///   - kept: How many tabs keep running.
  ///   - total: How many tabs there are in all, or 0 if none are open yet.
  /// - Returns: The sentence without its end, or nil if no tab keeps running.
  static func running(kept: Int, of total: Int) -> String? {
    subject(kept, of: total).map { "\($0) \(kept == 1 ? "keeps" : "keep") running" }
  }

  /// What to say when the connection is gone, starting with the reason.
  ///
  /// - Parameters:
  ///   - reason: Why it's gone, with or without a period at the end.
  ///   - kept: How many tabs keep running.
  ///   - total: How many tabs there are in all, or 0 if none are open yet.
  ///   - host: The name of the host.
  /// - Returns: The reason, and then which tabs keep running, if any do.
  static func lost(_ reason: String, kept: Int, of total: Int, on host: String) -> String {
    guard let tabs = running(kept: kept, of: total) else { return reason }
    // Some reasons are the server's own words.
    let end = reason.last?.isPunctuation == true ? "" : "."
    return "\(reason)\(end) \(tabs) on \(host)."
  }

  /// What closing a tab would end, or might end if nobody knows what runs in it.
  ///
  /// - Parameters:
  ///   - occupant: The program that has the tab's terminal, or nil if nobody knows.
  ///   - host: The name of the host.
  ///   - isInReach: Whether Tern can get to the tab's session now.
  /// - Returns: A sentence about what runs in the tab, and one about when closing the tab ends it.
  static func closing(_ occupant: TerminalOccupant?, on host: String, isInReach: Bool) -> String {
    let running =
      switch occupant {
      case .program(let name):
        "\(name ?? "A program") \(isInReach ? "is still" : "was") running on \(host)."
      case .shell, nil:
        "Something may still be running in it on \(host)."
      }
    let end =
      isInReach
      ? "Closing the tab ends it." : "If you close the tab, Tern ends it at the next chance."
    return "\(running) \(end)"
  }

  static func reconnected(kept: Int, of total: Int) -> String? {
    subject(kept, of: total).map { "Reconnected. \($0) kept running." }
  }

  /// What deleting a host does and doesn't do.
  static func deletion(of host: HostRecord) -> String {
    // Closed ones that are still in here couldn't be ended yet.
    let tabs = host.keptTabs.count + host.keptTabs.closed.count
    let agents = (host.agentSessions ?? []).count { $0.isKept && !$0.holderID.isEmpty }
    let agentNote: String? =
      switch agents {
      case 0: nil
      case 1: "A coding agent keeps running there. Stop it first if you don't need it."
      default:
        "\(agents) coding agents keep running there. Stop them first if you don't need them."
      }
    let notes = [running(kept: tabs, of: tabs).map { "\($0) on the server." }, agentNote]
      .compactMap(\.self)
    let server = notes.isEmpty ? "Nothing changes on the server." : notes.joined(separator: " ")
    return "This only removes it from Tern. \(server)"
  }

  private static func subject(_ kept: Int, of total: Int) -> String? {
    switch (kept, total) {
    case (...0, _): nil
    case (1, ...1): "Your tab"
    case (_, ...kept): "Your \(kept) tabs"
    default: "\(kept) of your \(total) tabs"
    }
  }
}
