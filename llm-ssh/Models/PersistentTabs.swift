import Foundation
import SwiftData

/// The tabs of a host that run in tmux, as this device remembers them.
///
/// Tern only touches sessions that are listed here, so tabs that another device opened are safe.
nonisolated struct KeptTabs: Codable, Equatable {
  struct Tab: Codable, Equatable {
    /// The name of the tmux session.
    var session: String
    /// Where the session was seen last, or nil if it never was.
    ///
    /// The tab is saved before its session is made. Otherwise a connection that drops in between
    /// would leave a session behind that nobody knows. The host's address may be another by now.
    var address: String?
    /// Another address that turned out not to have the session.
    var missingAt: String?
  }

  /// In the order they were opened.
  ///
  /// A tab whose session isn't at the host's new address gets another one there, by the same name.
  /// The first may well run on where it was, so then both are in here.
  var open: [Tab] = []
  /// Sessions of closed tabs that may still have to be ended on the server.
  var closed: [Tab] = []

  var isEmpty: Bool { open.isEmpty && closed.isEmpty }

  /// How many tabs run on, as far as is known, wherever that is.
  var count: Int { open.count { $0.address != nil } }

  /// How many tabs run at each address, as far as is known.
  var countsByAddress: [(address: String, count: Int)] {
    open.compactMap(\.address).reduce(into: []) { counts, address in
      if let index = counts.firstIndex(where: { $0.address == address }) {
        counts[index].count += 1
      } else {
        counts.append((address, 1))
      }
    }
  }

  /// The sessions to open at an address.
  ///
  /// That includes those from other addresses, since it may be a new name for the same server, but
  /// only until one turned out not to be there.
  func sessions(at address: String) -> [String] {
    var names: [String] = []
    for tab in open where tab.missingAt != address && !names.contains(tab.session) {
      let isClosed = closed.contains { $0.session == tab.session && $0.address == address }
      if !isClosed { names.append(tab.session) }
    }
    return names
  }

  /// How many tabs come back at an address, as far as is known.
  func count(at address: String) -> Int { sessions(at: address).count(where: hasStarted) }

  func hasStarted(_ session: String) -> Bool {
    open.contains { $0.session == session && $0.address != nil }
  }

  /// Where a session was seen last: at `address` if it ever was there, or else at another one.
  func lastAddress(of session: String, preferring address: String) -> String? {
    let addresses = open.filter { $0.session == session }.compactMap(\.address)
    return addresses.contains(address) ? address : addresses.first
  }

  mutating func add(_ session: String) {
    guard !open.contains(where: { $0.session == session }) else { return }
    open.append(Tab(session: session))
  }

  /// Notes that a session runs at an address.
  ///
  /// `isNew` says that it was made just now, because there was none.
  mutating func markStarted(_ session: String, at address: String, isNew: Bool) {
    let places = open.indices.filter { open[$0].session == session }
    guard let first = places.first, !places.contains(where: { open[$0].address == address })
    else { return }
    if isNew, hasStarted(session) {
      for index in places { open[index].missingAt = address }
      open.append(Tab(session: session, address: address))
    } else {
      open[first].address = address
      open[first].missingAt = nil
    }
  }

  /// Forgets a session that has ended at an address, or never started.
  mutating func remove(_ session: String, at address: String) {
    open.removeAll { $0.session == session && ($0.address ?? address) == address }
  }

  /// Notes that a session has to end, now or at the next connection.
  ///
  /// It's the one at `address`. Only if it was never seen there, it's the one from elsewhere.
  mutating func close(_ session: String, at address: String) {
    var tabs = open.filter { $0.session == session }
    let here = tabs.filter { ($0.address ?? address) == address }
    if !here.isEmpty { tabs = here }
    open.removeAll(where: tabs.contains)
    if tabs.isEmpty, !closed.contains(where: { $0.session == session }) {
      tabs = [Tab(session: session)]
    }
    closed += tabs.filter { !closed.contains($0) }
  }

  /// The closed tabs whose sessions have to end at an address.
  ///
  /// Those from elsewhere are among them, unless an open tab has a session by that name here.
  func tabsToEnd(at address: String) -> [Tab] {
    closed.filter { tab in
      tab.address == address
        || !open.contains { $0.session == tab.session && $0.address == address }
    }
  }

  /// Forgets closed tabs once a server has been told to end their sessions.
  ///
  /// `ended` are those that were there. Others may still run at the address where they were seen.
  mutating func forget(_ tabs: [Tab], ended: Set<String>, at address: String) {
    closed.removeAll {
      tabs.contains($0) && (ended.contains($0.session) || ($0.address ?? address) == address)
    }
  }
}

extension HostRecord {
  var keptTabs: KeptTabs {
    get { (try? JSONDecoder().decode(KeptTabs.self, from: keptTabsData)) ?? KeptTabs() }
    set {
      guard newValue != keptTabs, let data = try? JSONEncoder().encode(newValue) else { return }
      keptTabsData = data
    }
  }

  /// What the last look for tmux found, or nil if nobody looked yet.
  var tmuxDetection: TmuxDetection? {
    get { try? JSONDecoder().decode(TmuxDetection.self, from: tmuxDetectionData) }
    set {
      guard newValue != tmuxDetection else { return }
      tmuxDetectionData = newValue.flatMap { try? JSONEncoder().encode($0) } ?? Data()
    }
  }

  var tmux: TmuxAvailability { TmuxAvailability(tmuxDetection, customPath: tmuxPath) }
}

/// A line under the setting for persistent sessions in the host editor.
struct PersistenceNote: Equatable {
  enum Tone { case plain, good, bad }

  var text: String
  var tone = Tone.plain

  /// Explains what tabs on a host do with the settings as they are.
  ///
  /// `foundPath` is where Tern found a tmux by itself. `keptTabs` is how many tabs run in tmux at
  /// the host's address, and `elsewhere` how many do at others that it had before.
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
          KeptTabsText.keepRunning(kept: place.count, of: place.count)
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
  /// "1 tab", "2 tabs".
  static func count(_ tabs: Int) -> String { tabs == 1 ? "1 tab" : "\(tabs) tabs" }

  /// Who keeps running, as in "Your 2 tabs keep running", or nil if none of them do.
  static func keepRunning(kept: Int, of total: Int) -> String? {
    subject(kept, of: total).map { "\($0) \(kept == 1 ? "keeps" : "keep") running" }
  }

  /// What to say when the connection is gone, starting with the reason.
  static func lost(_ reason: String, kept: Int, of total: Int, on host: String) -> String {
    guard let tabs = keepRunning(kept: kept, of: total) else { return reason }
    // Some reasons are the server's own words.
    let end = reason.last?.isPunctuation == true ? "" : "."
    return "\(reason)\(end) \(tabs) on \(host)."
  }

  /// What closing a tab would end, or might end if `occupant` is nil because nobody knows.
  ///
  /// `isInReach` is false if Tern can't get to the tab's session now.
  static func closing(_ occupant: TerminalOccupant?, on host: String, isInReach: Bool) -> String {
    let running =
      switch occupant {
      case .program(let name):
        "\(name.isEmpty ? "A program" : name) \(isInReach ? "is still" : "was") running on \(host)."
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
    let server = keepRunning(kept: tabs, of: tabs).map { "\($0) on the server." }
    return "This only removes it from Tern. \(server ?? "Nothing changes on the server.")"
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
