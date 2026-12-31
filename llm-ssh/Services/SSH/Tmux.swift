import Foundation

/// A tmux that was found on a server.
nonisolated struct TmuxProgram: Codable, Equatable, Sendable {
  /// The oldest version that works: 3.2 added subscriptions and pausing to control mode.
  static let oldestVersion = "3.2"

  var path: String
  /// What `tmux -V` prints after the name, such as "3.2a".
  var version: String

  var label: String { "tmux \(version)" }

  /// Whether Tern can use this version.
  ///
  /// Some have no number, such as "master". Those pass, since they're usually recent.
  var isSupported: Bool {
    guard let match = version.firstMatch(of: /^(?:next-)?(\d+)\.(\d+)/),
      let major = Int(match.1),
      let minor = Int(match.2)
    else { return true }
    return (major, minor) >= (3, 2)
  }
}

/// What a look for tmux on a server found.
nonisolated struct TmuxDetection: Codable, Equatable, Sendable {
  /// The one on the PATH, or else in a usual place.
  var found: TmuxProgram?
  /// The path from the host's settings, as it was typed, or empty if there was none.
  var customPath = ""
  /// What is at `customPath`, or nil if that isn't tmux.
  var custom: TmuxProgram?
  /// Whether the server never got to the end of the search, so that nobody knows.
  ///
  /// Some only offer a menu, whatever they're asked to run, and csh can't read the search.
  var isInconclusive = false
}

/// Whether tabs on a host can run in tmux.
nonisolated enum TmuxAvailability: Equatable, Sendable {
  case notChecked
  /// The server didn't get to the end of the search.
  case unknown
  case available(TmuxProgram)
  case missing
  case tooOld(TmuxProgram)
  /// There's no tmux at the path from the host's settings.
  case wrongPath

  /// Judges the last look for tmux by the path that is set now.
  ///
  /// - Parameters:
  ///   - detection: What the look found, or nil if nobody looked yet.
  ///   - customPath: The path that is set, or empty if there is none.
  init(_ detection: TmuxDetection?, customPath: String) {
    guard let detection, customPath.isEmpty || customPath == detection.customPath else {
      self = .notChecked
      return
    }
    guard !detection.isInconclusive else {
      self = .unknown
      return
    }
    switch customPath.isEmpty ? detection.found : detection.custom {
    case let program? where program.isSupported: self = .available(program)
    case let program?: self = .tooOld(program)
    case nil: self = customPath.isEmpty ? .missing : .wrongPath
    }
  }

  /// False if it takes a change on the server, or another path, before there can be any.
  var allowsPersistentSessions: Bool {
    switch self {
    case .missing, .tooOld: false
    case .notChecked, .unknown, .available, .wrongPath: true
    }
  }

  var program: TmuxProgram? {
    if case .available(let program) = self { return program }
    return nil
  }
}

/// Tern's own tmux server on a host.
///
/// It has a socket of its own (`tmux -L`), so the user's sessions are never listed, attached to or
/// ended. How to talk to it is up to rust/src/tmux.
nonisolated struct TmuxServer: Equatable, Sendable {
  static let defaultSocket = "tern"

  var path: String
  var socket = Self.defaultSocket
  /// How many seconds pass between two looks at whether Tern is still there.
  ///
  /// A connection without a sign of life between two of them is over.
  var checkInterval = 30
  /// How many lines of scrollback come back from it, which is what the terminal keeps.
  var historyLines = ScrollbackLimit.standard.rawValue

  /// A name that no other tab has, on this device or another.
  static func newSessionName() -> String {
    "tern-" + UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(12)
  }
}

/// The program that has a terminal.
nonisolated enum TerminalOccupant: Equatable, Sendable {
  /// The shell waits at its prompt.
  case shell
  /// Something else, by its name, or nil if nobody knows it.
  case program(String?)
}

nonisolated extension SSHClientError {
  /// What tmux did wrong, as the start of a sentence.
  ///
  /// Nil if it wasn't tmux.
  var tmuxSummary: String? {
    switch self {
    case .tmuxFailed(""): "tmux didn't start"
    case .tmuxFailed(let reason): "tmux didn't start (\(reason))"
    case .tmuxSilent: "tmux didn't answer"
    default: nil
    }
  }
}
