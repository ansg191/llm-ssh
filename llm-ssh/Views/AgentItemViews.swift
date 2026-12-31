import Foundation
import SwiftUI

/// A part of a conversation as it's shown: an item, or what the agent did in a row.
enum AgentSegment: Identifiable, Equatable {
  case item(AgentItem)
  /// What the agent did in a row, which is at least one step.
  case tools([Step])
  /// Changes to files that are done, with the ID of their item.
  case changes(id: Int, AgentTool)

  /// Something that the agent did, with its item ID.
  struct Step: Identifiable, Equatable {
    let id: Int
    let tool: AgentTool
  }

  var id: Int {
    switch self {
    case .item(let item): item.id
    case .tools(let steps): steps[0].id
    case .changes(let id, _): id
    }
  }

  /// Where to start showing a conversation whose end is on the screen.
  ///
  /// The views of all segments that are shown exist, since guesses about their heights would make
  /// the conversation jump. So a long one can't be shown from its start. This moves on in steps, so
  /// that something at the top only goes away now and then.
  ///
  /// - Parameter count: How many segments there are.
  /// - Returns: The index of the first segment to show. In a long conversation, 60 to 89 are left.
  static func firstShown(of count: Int) -> Int { max(0, count - 60) / 30 * 30 }

  /// Puts a conversation together for the screen.
  ///
  /// - Parameter items: The items of the conversation, in order.
  /// - Returns: The segments, with what the agent did in a row in one.
  static func all(of items: [AgentItem]) -> [AgentSegment] {
    var segments: [AgentSegment] = []
    for item in items {
      guard case .tool(let tool) = item.content else {
        segments.append(.item(item))
        continue
      }
      if tool.status == .done, !tool.diffs.isEmpty {
        segments.append(.changes(id: item.id, tool))
        continue
      }
      let step = Step(id: item.id, tool: tool)
      if case .tools(let steps)? = segments.last {
        segments[segments.count - 1] = .tools(steps + [step])
      } else {
        segments.append(.tools([step]))
      }
    }
    return segments
  }
}

struct AgentSegmentView: View {
  let segment: AgentSegment
  let session: AgentSession

  var body: some View {
    switch segment {
    case .item(let item): view(of: item)
    case .tools(let steps):
      VStack(spacing: 0) {
        ForEach(steps) { step in
          AgentToolRow(tool: step.tool, duration: session.durations[step.id])
          if step.id != steps.last?.id {
            Rectangle().fill(Theme.divider).frame(height: 1)
          }
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 4)
      .card(radius: 12)
    case .changes(_, let tool):
      ForEach(Array(tool.diffs.enumerated()), id: \.offset) { _, diff in AgentDiffView(diff: diff) }
    }
  }

  @ViewBuilder
  private func view(of item: AgentItem) -> some View {
    switch item.content {
    case .user(let text):
      HStack {
        Spacer(minLength: 48)
        Text(text)
          .font(.system(size: 15))
          .foregroundStyle(Theme.text)
          .textSelection(.enabled)
          .padding(.horizontal, 12)
          .padding(.vertical, 9)
          .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surfaceRaised)
          )
          .accessibilityLabel("You: \(text)")
      }
    case .agent(let text): ReplyText(text: text)
    case .thought(let text):
      AgentThoughtRow(
        text: text,
        duration: session.durations[item.id],
        isRunning: session.state.phase == .working && item.id == session.items.count - 1
      )
    case .plan(let entries): AgentPlanCard(entries: entries)
    case .tool(let tool): AgentToolRow(tool: tool, duration: session.durations[item.id])
    case .stopped(let reason):
      Label(Self.text(for: reason), systemImage: "stop.circle")
        .font(.system(size: 12.5))
        .foregroundStyle(Theme.textMuted)
    case .failed(let message):
      Label(message, systemImage: "exclamationmark.circle")
        .font(.system(size: 13.5))
        .foregroundStyle(Theme.dangerSoft)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private static func text(for reason: AgentItem.StopReason) -> String {
    switch reason {
    case .cancelled: "Stopped"
    case .maxTokens: "Stopped at the longest answer that the model can give"
    case .maxRequests: "Stopped after the most steps that the agent takes at once"
    case .refusal: "The model declined to go on"
    case .other: "Stopped early"
    }
  }
}

/// What the agent thought, folded up.
private struct AgentThoughtRow: View {
  let text: String
  let duration: Duration?
  let isRunning: Bool
  @State private var isExpanded = false

  private var title: String {
    if isRunning { return "Thinking…" }
    return duration.map { "Thought for \(AgentText.duration($0))" } ?? "Thought"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button(
        action: { withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() } },
        label: {
          HStack(spacing: 7) {
            if isRunning {
              ProgressView().controlSize(.mini).tint(Theme.accent)
            } else {
              Image(systemName: "lightbulb").font(.system(size: 12))
            }
            Text(title)
            Disclosure(isExpanded: isExpanded)
          }
          .font(.system(size: 12.5))
          .foregroundStyle(Theme.textMuted)
          .frame(minHeight: 28)
          .contentShape(Rectangle())
        }
      )
      .buttonStyle(.plain)
      .accessibilityLabel(title)
      .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
      if isExpanded {
        Text(AttributedString.tern(markdown: text))
          .font(.system(size: 13.5))
          .foregroundStyle(Theme.textSecondary)
          .textSelection(.enabled)
          .padding(.leading, 19)
      }
    }
  }
}

/// The small arrow on something that can be unfolded.
private struct Disclosure: View {
  let isExpanded: Bool

  var body: some View {
    Image(systemName: "chevron.right")
      .font(.system(size: 9, weight: .semibold))
      .foregroundStyle(Theme.textMuted)
      .rotationEffect(.degrees(isExpanded ? 90 : 0))
      .accessibilityHidden(true)
  }
}

private struct AgentPlanCard: View {
  let entries: [AgentPlanEntry]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Plan").font(.system(size: 12.5, weight: .semibold))
        Spacer()
        Text("\(entries.count { $0.status == .done }) of \(entries.count)")
          .font(.system(size: 12))
      }
      .foregroundStyle(Theme.textMuted)
      ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
        HStack(alignment: .top, spacing: 9) {
          // As high as a line of the text.
          AgentStatusIcon(status: entry.status)
            .frame(width: 15, height: 17)
          Text(entry.text)
            .font(.system(size: 13.5, weight: entry.status == .running ? .medium : .regular))
            .foregroundStyle(entry.status == .running ? Theme.text : Theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .card(radius: 12)
  }
}

private struct AgentStatusIcon: View {
  let status: AgentStatus

  var body: some View {
    switch status {
    case .pending:
      Image(systemName: "circle").font(.system(size: 13)).foregroundStyle(Theme.textFaint)
        .accessibilityLabel("Not started")
    case .running:
      ProgressView().controlSize(.mini).tint(Theme.accent)
        .accessibilityLabel("In progress")
    case .done:
      Image(systemName: "checkmark.circle.fill").font(.system(size: 13))
        .foregroundStyle(Theme.success)
        .accessibilityLabel("Done")
    case .failed:
      Image(systemName: "xmark.circle.fill").font(.system(size: 13)).foregroundStyle(Theme.danger)
        .accessibilityLabel("Failed")
    case .stopped:
      Image(systemName: "stop.circle").font(.system(size: 13)).foregroundStyle(Theme.textMuted)
        .accessibilityLabel("Stopped")
    }
  }
}

/// Something that the agent did, with its output folded up.
private struct AgentToolRow: View {
  let tool: AgentTool
  let duration: Duration?
  @State private var isExpanded = false

  private var hasMore: Bool {
    !tool.output.isEmpty || !tool.diffs.isEmpty || tool.command?.contains("\n") == true
      || (tool.command?.count ?? 0) > 30
  }

  /// What it's about: the command or the file, or else what the agent calls it.
  private var subject: String {
    if let command = tool.command { return AgentText.oneLine(command) }
    guard let path = tool.path else { return AgentText.oneLine(tool.title) }
    guard tool.status == .running else { return path }
    return switch tool.kind {
    case .edit: "Editing \(path)"
    case .read: "Reading \(path)"
    case .delete: "Deleting \(path)"
    default: path
    }
  }

  private var isCode: Bool {
    tool.command != nil || (tool.path != nil && tool.status != .running)
  }

  private var detail: String? {
    if let duration, tool.kind == .execute { return AgentText.duration(duration) }
    guard tool.status == .done, tool.lineCount > 0 else { return nil }
    return tool.lineCount == 1 ? "1 line" : "\(tool.lineCount) lines"
  }

  private var systemImage: String {
    switch tool.kind {
    case .execute: "terminal"
    case .edit: "pencil"
    case .read: "doc.text"
    case .delete: "trash"
    case .move: "arrow.right.doc.on.clipboard"
    case .search: "magnifyingglass"
    case .fetch: "globe"
    case .think: "lightbulb"
    case .switchMode: "slider.horizontal.3"
    case .other: "wrench.adjustable"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if hasMore {
        Button(
          action: { withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() } },
          label: { row }
        )
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        if isExpanded {
          AgentToolDetails(tool: tool).padding(.bottom, 8)
        }
      } else {
        row.accessibilityElement(children: .combine)
      }
    }
  }

  private var row: some View {
    HStack(spacing: 9) {
      Image(systemName: systemImage)
        .font(.system(size: 13))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 16)
        .accessibilityHidden(true)
      Text(subject)
        .font(isCode ? .mono(12.5) : .system(size: 13.5))
        .foregroundStyle(tool.status == .failed ? Theme.dangerSoft : Theme.text)
        .lineLimit(1)
        .truncationMode(isCode && tool.command == nil ? .head : .tail)
      Spacer(minLength: 6)
      if let detail {
        Text(detail)
          .font(.system(size: 12))
          .foregroundStyle(Theme.textMuted)
          .fixedSize()
      }
      AgentStatusIcon(status: tool.status)
      if hasMore { Disclosure(isExpanded: isExpanded) }
    }
    .frame(minHeight: 34)
    .contentShape(Rectangle())
  }
}

/// All of a command and its output.
private struct AgentToolDetails: View {
  private static let shownLines = 60

  let tool: AgentTool
  @State private var showAll = false

  var body: some View {
    let lines = tool.output.components(separatedBy: "\n")
    let output = showAll ? lines : lines.suffix(Self.shownLines)
    VStack(alignment: .leading, spacing: 8) {
      if let command = tool.command {
        Text("$ " + AgentText.visible(command))
          .font(.mono(12))
          .foregroundStyle(Theme.text)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let folder = tool.folder {
        Text("in \(AgentText.visible(folder))").font(.mono(11.5)).foregroundStyle(Theme.textMuted)
      }
      ForEach(Array(tool.diffs.enumerated()), id: \.offset) { _, diff in AgentDiffView(diff: diff) }
      if !tool.output.isEmpty {
        if output.count < lines.count {
          Button("Show \(lines.count - output.count) earlier lines") { showAll = true }
            .font(.system(size: 12))
            .foregroundStyle(Theme.accent)
            .buttonStyle(.plain)
        }
        if tool.lineCount > lines.count {
          Text("The output had \(tool.lineCount) lines. This is the end of it.")
            .font(.system(size: 12))
            .foregroundStyle(Theme.textMuted)
        }
        ScrollView(.horizontal, showsIndicators: false) {
          Text(output.joined(separator: "\n"))
            .font(.mono(11.5))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize()
        }
      }
    }
    .textSelection(.enabled)
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.background))
  }
}

/// A change to a file, line by line.
private struct AgentDiffView: View {
  let diff: AgentDiff

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Text(AgentText.visible(diff.path))
          .foregroundStyle(Theme.textSecondary)
          .lineLimit(1)
          .truncationMode(.head)
        if diff.isNew {
          Text("new").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
        }
        Spacer(minLength: 8)
        if diff.added > 0 { Text("+\(diff.added)").foregroundStyle(Theme.successSoft) }
        if diff.removed > 0 { Text("−\(diff.removed)").foregroundStyle(Theme.dangerSoft) }
      }
      .font(.mono(12))
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(
        "\(diff.isNew ? "New file" : "Changed") \(AgentText.visible(diff.path)), "
          + "\(diff.added) added, \(diff.removed) removed"
      )
      if !diff.hunks.isEmpty {
        Rectangle().fill(Theme.divider).frame(height: 1)
        ScrollView(.horizontal, showsIndicators: false) {
          VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(diff.hunks.enumerated()), id: \.offset) { index, hunk in
              if index > 0 {
                Text("⋯").foregroundStyle(Theme.textMuted).padding(.horizontal, 10)
              }
              ForEach(Array(hunk.enumerated()), id: \.offset) { _, line in row(line) }
            }
          }
          .font(.mono(11.5))
          .textSelection(.enabled)
          .containerRelativeFrame(.horizontal, alignment: .leading) { width, _ in width }
          .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 6)
      }
      if diff.isCut {
        Text("There's more than this.")
          .font(.system(size: 12))
          .foregroundStyle(Theme.textMuted)
          .padding(.horizontal, 12)
          .padding(.bottom, 8)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .card(radius: 12)
  }

  private var numberWidth: Int {
    String(diff.hunks.joined().map(\.number).max() ?? 0).count
  }

  private func row(_ line: AgentDiff.Line) -> some View {
    let (mark, color, background): (String, Color, Color) =
      switch line.kind {
      case .same: (" ", Theme.textMuted, .clear)
      case .added: ("+", Theme.successSoft, Theme.successBG)
      case .removed: ("−", Theme.dangerSoft, Theme.dangerBG)
      }
    let number = line.isContinued ? "" : String(line.number)
    let padding = String(repeating: " ", count: max(0, numberWidth - number.count))
    let text = AgentText.visible(line.text)
    return Text("\(padding)\(number) \(mark)\(text)")
      .foregroundStyle(color)
      .padding(.horizontal, 10)
      .padding(.vertical, 1.5)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(background)
      .accessibilityLabel(
        "\(line.kind.rawValue), \(line.isContinued ? "rest of " : "")line \(line.number): \(text)"
      )
  }
}

/// Something that the agent only does if the user lets it.
struct AgentPermissionCard: View {
  let permission: AgentPermission
  let agentName: String
  /// How many the agent waits for.
  let count: Int
  /// How high the card may get.
  let maxHeight: CGFloat
  let onAnswer: (AgentPermission.Option) -> Void
  @State private var showInput: Bool
  @State private var height: CGFloat = 0

  init(
    permission: AgentPermission,
    agentName: String,
    count: Int,
    maxHeight: CGFloat,
    onAnswer: @escaping (AgentPermission.Option) -> Void
  ) {
    self.permission = permission
    self.agentName = agentName
    self.count = count
    self.maxHeight = maxHeight
    self.onAnswer = onAnswer
    // If nothing else says what this is about, that does.
    let tool = permission.tool
    _showInput = State(initialValue: tool.command == nil && tool.path == nil && tool.diffs.isEmpty)
  }

  private var tool: AgentTool { permission.tool }

  private var title: String {
    let what =
      switch tool.kind {
      case .execute: tool.command == nil ? "wants your OK" : "wants to run"
      case .edit: "wants to change"
      case .read: "wants to read"
      case .delete: "wants to delete"
      case .move: "wants to move"
      case .fetch: "wants to load"
      default: "wants your OK"
      }
    return "\(agentName) \(what)"
  }

  /// What the agent calls it, unless that says nothing new.
  private var subtitle: String? {
    let title = tool.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty || title == tool.command || title == tool.path ? nil : title
  }

  /// Everything that the agent passes to the tool, unless that's only the command.
  private var input: String? {
    guard let input = permission.input else { return nil }
    let fields = try? JSONDecoder().decode([String: String].self, from: Data(input.utf8))
    return fields != nil && fields == tool.command.map { ["command": $0] } ? nil : input
  }

  /// The answer that says no this once, which has a button of its own.
  private var reject: AgentPermission.Option? {
    permission.options.first { $0.kind == .rejectOnce }
  }

  /// The answer that says yes this once, which has a button of its own.
  private var allow: AgentPermission.Option? { permission.options.first { $0.kind == .allowOnce } }

  /// The answers that are listed below those two.
  private var others: [AgentPermission.Option] {
    permission.options.filter { $0.id != reject?.id && $0.id != allow?.id }
  }

  /// How high the part about what the agent wants gets before it scrolls.
  ///
  /// The answers always have to be on the screen.
  private var maxSubjectHeight: CGFloat {
    let rest: CGFloat = 150 + 42 * CGFloat(others.count)
    return min(280, max(60, maxHeight - rest))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(systemName: "hand.raised")
        Text(title)
        Spacer(minLength: 0)
        if count > 1 {
          Text("1 of \(count)").foregroundStyle(Theme.textMuted)
        }
      }
      .font(.system(size: 12.5, weight: .semibold))
      .foregroundStyle(Theme.accent)
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      ScrollView {
        subject
          .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { height = $0 })
      }
      .frame(height: min(height, maxSubjectHeight))
      .scrollBounceBehavior(.basedOnSize)
      if height > maxSubjectHeight {
        // Nobody should miss the end of a command.
        Label("Scroll to see all of it", systemImage: "arrow.up.arrow.down")
          .font(.system(size: 12))
          .foregroundStyle(Theme.accent)
      }
      answers
    }
    .padding(14)
    .card(radius: 14, stroke: Theme.accent.opacity(0.6))
  }

  private var subject: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let subtitle {
        Text(AgentText.visible(subtitle))
          .font(.system(size: 14))
          .foregroundStyle(Theme.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let command = tool.command {
        code("$ " + AgentText.visible(command))
      } else if let path = tool.path, tool.diffs.isEmpty {
        code(AgentText.visible(path))
      }
      if let folder = tool.folder {
        Text("In \(AgentText.visible(folder))")
          .font(.mono(12))
          .foregroundStyle(Theme.textMuted)
      }
      ForEach(Array(tool.diffs.enumerated()), id: \.offset) { _, diff in AgentDiffView(diff: diff) }
      if let input {
        Button(
          action: { showInput.toggle() },
          label: {
            HStack(spacing: 6) {
              Text("Details")
              Disclosure(isExpanded: showInput)
            }
            .font(.system(size: 12.5))
            .foregroundStyle(Theme.textMuted)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
          }
        )
        .buttonStyle(.plain)
        .accessibilityValue(showInput ? "Expanded" : "Collapsed")
        if showInput { code(AgentText.visible(input), size: 12) }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func code(_ text: String, size: CGFloat = 13) -> some View {
    Text(text)
      .font(.mono(size))
      .foregroundStyle(Theme.text)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.background))
  }

  @ViewBuilder
  private var answers: some View {
    if reject != nil || allow != nil {
      HStack(spacing: 10) {
        if let reject {
          Button(AgentText.visible(reject.name)) { onAnswer(reject) }.buttonStyle(.tern(.reject))
        }
        if let allow {
          Button(AgentText.visible(allow.name)) { onAnswer(allow) }.buttonStyle(.tern(.primary))
        }
      }
    }
    ForEach(others) { option in
      let isRejection = option.kind == .rejectAlways
      Button(AgentText.visible(option.name)) { onAnswer(option) }
        .font(.system(size: 13.5))
        .foregroundStyle(isRejection ? Theme.danger : Theme.textSecondary)
        .frame(maxWidth: .infinity, minHeight: 32)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
    }
  }
}
