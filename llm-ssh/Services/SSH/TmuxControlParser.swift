import Foundation

/// Reads what tmux prints in control mode (`tmux -C`), one line at a time.
///
/// Output of the program in the pane comes as `%output` lines, in between notifications and the
/// replies to commands. The bytes may arrive split anywhere.
nonisolated struct TmuxControlParser {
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

  private struct Block {
    /// The time, number and flags after `%begin`, which the end of the block repeats.
    var arguments: ArraySlice<UInt8>
    var lines: [[UInt8]] = []
    var size = 0
  }

  /// The start of a line whose end hasn't arrived yet.
  private var partial: [UInt8] = []
  private var block: Block?

  /// Whether something has gone on for much longer than anything that tmux sends.
  var isOverflowing: Bool { partial.count + (block?.size ?? 0) > 1 << 24 }

  mutating func read(_ bytes: [UInt8]) -> [Message] {
    var messages: [Message] = []
    var rest = bytes[...]
    while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
      let line = rest[..<newline]
      rest = rest[(newline + 1)...]
      if partial.isEmpty {
        if let message = message(for: line) { messages.append(message) }
      } else {
        partial += line
        if let message = message(for: partial[...]) { messages.append(message) }
        partial = []
      }
    }
    partial += rest
    return messages
  }

  private mutating func message(for line: ArraySlice<UInt8>) -> Message? {
    if block != nil { return messageInBlock(for: line) }
    guard line.first == UInt8(ascii: "%") else {
      return line.isEmpty ? nil : .text(Self.text(line))
    }
    let (name, arguments) = Self.splitWord(line)
    // By far the most common one, so it comes first.
    if name.elementsEqual("%output".utf8) {
      let (pane, data) = Self.splitWord(arguments)
      return .output(pane: Self.text(pane), bytes: Self.unescape(data))
    }
    switch Self.text(name) {
    case "%extended-output":
      // The pane, how late it is, maybe more words in later versions, and the data after " : ".
      guard let colon = Self.firstRange(of: " : ", in: arguments) else { return nil }
      return .output(
        pane: Self.text(Self.splitWord(arguments).word),
        bytes: Self.unescape(arguments[colon.upperBound...])
      )
    case "%begin":
      block = Block(arguments: arguments)
      return nil
    case "%session-changed":
      return .attached
    case "%pause":
      return .paused(pane: Self.text(Self.splitWord(arguments).word))
    case "%subscription-changed":
      // The name, some IDs, and the value after " : ".
      guard let colon = Self.firstRange(of: " : ", in: arguments) else { return nil }
      return .value(
        name: Self.text(Self.splitWord(arguments).word),
        Self.text(arguments[colon.upperBound...])
      )
    case "%exit":
      return .exit(reason: arguments.isEmpty ? nil : Self.text(arguments))
    default:
      return nil
    }
  }

  private mutating func messageInBlock(for line: ArraySlice<UInt8>) -> Message? {
    guard let current = block else { return nil }
    // Whatever a command prints may look like the end of a block, but not with these arguments.
    let (name, arguments) = Self.splitWord(line)
    let succeeded = name.elementsEqual("%end".utf8)
    guard succeeded || name.elementsEqual("%error".utf8), arguments == current.arguments else {
      block?.lines.append(Array(line))
      block?.size += line.count + 1
      return nil
    }
    block = nil
    let flags = Self.text(current.arguments).split(separator: " ").last.flatMap { Int($0) } ?? 0
    return .reply(
      Reply(isRequested: flags & 1 != 0, succeeded: succeeded, lines: current.lines)
    )
  }

  /// Undoes tmux's escapes: control characters and backslashes come as three octal digits.
  static func unescape(_ data: ArraySlice<UInt8>) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(data.count)
    var index = data.startIndex
    while index < data.endIndex {
      let byte = data[index]
      if byte == UInt8(ascii: "\\"), let value = octal(data[(index + 1)...].prefix(3)) {
        bytes.append(value)
        index += 4
      } else {
        bytes.append(byte)
        index += 1
      }
    }
    return bytes
  }

  private static func octal(_ digits: ArraySlice<UInt8>) -> UInt8? {
    guard digits.count == 3 else { return nil }
    var value = 0
    for digit in digits {
      guard (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(digit) else { return nil }
      value = value * 8 + Int(digit - UInt8(ascii: "0"))
    }
    return UInt8(exactly: value)
  }

  private static func splitWord(
    _ line: ArraySlice<UInt8>
  ) -> (word: ArraySlice<UInt8>, rest: ArraySlice<UInt8>) {
    guard let space = line.firstIndex(of: UInt8(ascii: " ")) else { return (line, []) }
    return (line[..<space], line[(space + 1)...])
  }

  private static func firstRange(
    of text: String,
    in bytes: ArraySlice<UInt8>
  ) -> Range<Int>? {
    bytes.firstRange(of: Array(text.utf8))
  }

  private static func text(_ bytes: ArraySlice<UInt8>) -> String {
    String(decoding: bytes, as: UTF8.self)
  }
}
