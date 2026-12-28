import Foundation

/// Everything Tern sends to a language model: instructions, prompt templates, tool descriptions and
/// tool results.
///
/// The text lives in Prompts.xcstrings, as Apple recommends for Foundation Models prompts, and Xcode
/// generates a property or function here for each entry: "connect.failed-v1" becomes
/// `connectFailedV1`. Keys carry a version: to change a prompt for a new model, add a "-v2" entry
/// beside the old one instead of editing it, then use the new name in the code.
///
/// Read a prompt without values with `String(localized: .Prompts.connectNoneV1)`, and fill one in
/// with `String(prompt: Prompts.connectFailedV1, name, reason)`.
///
/// Templates use %@ (or %1$@, %2$@ for several) for the values filled in. Keys starting with
/// "guide." describe the fields of tool arguments and structured outputs (@Guide).
typealias Prompts = LocalizedStringResource.Prompts

nonisolated extension String {
  /// The prompt with its values filled in, exactly as they are.
  ///
  /// `String(localized:)` would wrap every value in invisible direction characters (U+2068 and
  /// U+2069) as soon as one of them has right-to-left text. The model would then see, and could
  /// repeat, commands and server names that aren't the real ones. So Foundation only fills in
  /// markers here, which the values then replace.
  init<each Value: StringProtocol & RangeReplaceableCollection>(
    prompt: (repeat each Value) -> LocalizedStringResource,
    _ values: repeat each Value
  ) {
    let separator: Character = "\u{1A}"
    var filledIn: [String] = []
    func marker<V: StringProtocol & RangeReplaceableCollection>(for value: V) -> V {
      filledIn.append(String(value))
      return V("\(separator)\(filledIn.count - 1)\(separator)")
    }
    let template = String(localized: prompt(repeat marker(for: each values)))
    // Every second part is the number of a value.
    let parts = template.split(separator: separator, omittingEmptySubsequences: false)
    self = parts.enumerated().map { offset, part in
      if !offset.isMultiple(of: 2), let index = Int(part) { filledIn[index] } else { String(part) }
    }.joined()
  }
}
