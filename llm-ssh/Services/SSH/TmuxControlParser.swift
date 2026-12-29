import Foundation
import TernSSH

/// Reads what tmux prints in control mode (`tmux -C`).
///
/// Rust finds the messages, and this copies them out. The bytes may arrive split anywhere.
///
/// It can't be copied, and reading changes it. So whoever reads has Rust's parser to themselves.
nonisolated struct TmuxControlParser: ~Copyable, Sendable {
  enum Message: Equatable, Sendable {
    /// What the program in a pane wrote.
    case output(pane: String, bytes: [UInt8])
    case reply(Reply)
    /// tmux holds back the pane's output, because it wasn't read for too long.
    case paused(pane: String)
    /// The client has its session now.
    case attached
    /// A format that Tern subscribed to has a new value.
    case value(name: String, String)
    /// tmux ended the conversation, with a reason if it gave one.
    case exit(reason: String?)
    /// Something that isn't part of the protocol, such as why tmux can't start.
    case text(String)
  }

  /// The answer to one command.
  struct Reply: Equatable, Sendable {
    /// False for the commands that tmux was started with, rather than one that Tern sent.
    var isRequested: Bool
    var succeeded: Bool
    /// The lines that the command printed.
    ///
    /// They're raw: a captured screen isn't always valid UTF-8.
    var lines: [[UInt8]]
  }

  private let handle = unsafe RustHandle(
    owning: tern_tmux_parser_new(),
    freedBy: tern_tmux_parser_free
  )

  /// Whether something has gone on for much longer than anything that tmux sends.
  var isOverflowing: Bool { unsafe handle.use { unsafe tern_tmux_parser_is_overflowing($0) } }

  mutating func read(_ bytes: [UInt8]) -> [Message] {
    unsafe handle.use { parser in
      unsafe bytes.withSlice { unsafe tern_tmux_parser_feed(parser, $0) }
      var messages: [Message] = []
      while true {
        // Rust lends the bytes in it until the next call, and they're copied before that.
        let next = unsafe tern_tmux_parser_next(parser)
        switch unsafe next.kind {
        case TernTmuxMessageKind_None:
          return messages
        case TernTmuxMessageKind_Output:
          unsafe messages.append(.output(pane: next.name.string, bytes: next.data.bytes))
        case TernTmuxMessageKind_Reply:
          // Every line ends with a newline, so nothing comes after the last one.
          let lines = unsafe next.data.bytes
            .split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
          let reply = unsafe Reply(
            isRequested: next.is_requested,
            succeeded: next.succeeded,
            lines: lines.map(Array.init)
          )
          messages.append(.reply(reply))
        case TernTmuxMessageKind_Paused:
          unsafe messages.append(.paused(pane: next.name.string))
        case TernTmuxMessageKind_Attached:
          messages.append(.attached)
        case TernTmuxMessageKind_Value:
          unsafe messages.append(.value(name: next.name.string, next.data.string))
        case TernTmuxMessageKind_Exit:
          let reason = unsafe next.data.string
          messages.append(.exit(reason: reason.isEmpty ? nil : reason))
        case TernTmuxMessageKind_Text:
          unsafe messages.append(.text(next.data.string))
        default:
          preconditionFailure("Rust found a message that Swift doesn't know")
        }
      }
    }
  }

  /// Undoes the escapes in what `capture-pane -C` prints.
  static func unescape(_ data: [UInt8]) -> [UInt8] {
    unsafe data.withSlice { unsafe tern_tmux_unescape($0).take(Array.init) }
  }
}
