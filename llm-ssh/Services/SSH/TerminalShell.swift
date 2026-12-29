import Foundation

/// What a terminal tab shows: a shell on its own SSH channel, or one inside tmux.
nonisolated protocol TerminalShell: AnyObject, Sendable {
  /// Whether something on the server already answers the questions that programs ask their
  /// terminal, such as where the cursor is.
  var answersQueries: Bool { get }

  /// Waits for the next event, or returns nil if this task is cancelled.
  ///
  /// One call at a time.
  func nextEvent() async -> ShellEvent?

  /// Queues input, which leaves in the order it was written.
  func write(_ bytes: ArraySlice<UInt8>)

  func resize(columns: Int, rows: Int)

  /// Lets go of the shell.
  ///
  /// One inside tmux keeps running.
  func close()
}

nonisolated enum ShellEvent: Equatable, Sendable {
  case output([UInt8])
  /// Replaces everything on screen and in the scrollback.
  case screen(TmuxScreen)
  /// The row that the cursor is on by now, for a terminal that has become taller.
  case cursorRow(Int)
  /// The program that has the terminal, or nil while that's the shell itself.
  case program(String?)
  /// Nothing comes after this.
  ///
  /// `connectionLost` means that the whole connection went away.
  case closed(exitStatus: Int?, connectionLost: Bool)
}

nonisolated extension SSHChannel: TerminalShell {
  var answersQueries: Bool { false }

  func nextEvent() async -> ShellEvent? {
    switch await read() {
    case .output(let bytes): .output(bytes)
    case .closed(let status, let lost): .closed(exitStatus: status, connectionLost: lost)
    case nil: nil
    }
  }
}
