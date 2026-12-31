import Foundation
import SwiftData
import SwiftUI

/// The Agents tab: sessions with coding agents on all hosts.
struct AgentsView: View {
  /// Where a session goes in the list.
  private enum SessionGroup: String, CaseIterable {
    case needsYou = "Needs you"
    case working = "Working"
    case earlier = "Earlier"
  }

  @Environment(AppModel.self)
  private var model
  @Query(sort: \AgentSessionRecord.updatedAt, order: .reverse)
  private var records: [AgentSessionRecord]
  @Query(sort: \HostRecord.name)
  private var hosts: [HostRecord]

  var body: some View {
    @Bindable var model = model
    NavigationStack(path: $model.agentPath) {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          header
          if records.isEmpty {
            emptyState
          } else {
            // The times go on while nothing else changes.
            TimelineView(.everyMinute) { timeline in
              VStack(alignment: .leading, spacing: 10) { sections(at: timeline.date) }
            }
          }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 24)
      }
      .background(Theme.background)
      .hideNavigationBar()
      .navigationDestination(for: UUID.self) { id in
        if let record = records.first(where: { $0.recordID == id }),
          let session = model.agentSession(for: record)
        {
          AgentSessionView(session: session)
        }
      }
    }
    .sheet(
      isPresented: $model.isStartingAgent,
      onDismiss: { model.dropAgentDraft() },
      content: { NewAgentSessionView() }
    )
  }

  private var header: some View {
    HStack {
      Text("Agents")
        .font(.system(size: 32, weight: .bold))
        .tracking(-0.64)
        .foregroundStyle(Theme.text)
        .accessibilityAddTraits(.isHeader)
      Spacer()
      if !records.isEmpty {
        Button(
          action: { model.isStartingAgent = true },
          label: {
            Image(systemName: "plus")
              .font(.system(size: 18, weight: .medium))
              .foregroundStyle(Theme.accent)
              .frame(width: 44, height: 44)
              .background(Circle().fill(Theme.surface))
              .overlay(Circle().strokeBorder(Theme.border, lineWidth: 1))
          }
        )
        .buttonStyle(.plain)
        .accessibilityLabel("New session")
      }
    }
    .frame(minHeight: 44)
  }

  @ViewBuilder
  private func sections(at date: Date) -> some View {
    let byGroup = Dictionary(grouping: records, by: group)
    ForEach(SessionGroup.allCases, id: \.self) { group in
      if let records = byGroup[group] {
        SectionLabel(group.rawValue)
          .padding(.top, 8)
          .accessibilityAddTraits(.isHeader)
        ForEach(records) { record in
          AgentSessionRow(record: record, isEarlier: group == .earlier, now: date)
        }
      }
    }
  }

  private func group(of record: AgentSessionRecord) -> SessionGroup {
    // An agent without tmux ended with its connection, whatever it was doing.
    guard record.isKept || model.isAttached(record) else { return .earlier }
    return switch record.phase {
    case .needsYou: .needsYou
    case .working: .working
    default: .earlier
    }
  }

  private var emptyState: some View {
    VStack(spacing: 12) {
      Image(systemName: "chevron.left.chevron.right")
        .font(.system(size: 30, weight: .medium))
        .foregroundStyle(Theme.accent)
        .accessibilityHidden(true)
      Text("No agent sessions yet")
        .font(.system(size: 20, weight: .bold))
        .foregroundStyle(Theme.text)
      Text(
        """
        Give a coding agent like opencode or fx a job on one of your servers. It runs there, with \
        its own login.
        """
      )
      .font(.system(size: 14.5))
      .foregroundStyle(Theme.textSecondary)
      .fixedSize(horizontal: false, vertical: true)
      Button("New session") { model.isStartingAgent = true }
        .buttonStyle(.tern(.primary, height: 48))
        .padding(.top, 10)
      let names = hosts.filter { !$0.enabledAgents.isEmpty }.map(\.name)
      if !names.isEmpty {
        Text("Found on \(names.formatted(.list(type: .and)))")
          .font(.system(size: 12.5))
          .foregroundStyle(Theme.textMuted)
      }
    }
    .multilineTextAlignment(.center)
    .padding(.horizontal, 8)
    .frame(maxWidth: .infinity)
    .containerRelativeFrame(.vertical, alignment: .center) { height, _ in height * 0.7 }
  }
}

private struct AgentSessionRow: View {
  @Environment(AppModel.self)
  private var model
  let record: AgentSessionRecord
  let isEarlier: Bool
  let now: Date
  @State private var confirmStop = false

  private var isAttached: Bool { model.isAttached(record) }

  /// Whether the last that Tern heard may not be true any more.
  private var isOutdated: Bool { record.phase == .working && !isAttached }

  private var preview: String {
    isOutdated ? "Was working when you disconnected" : record.preview
  }

  var body: some View {
    Button(
      action: { model.openAgentSession(record) },
      label: {
        VStack(alignment: .leading, spacing: 7) {
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(record.displayTitle)
              .font(.system(size: 15, weight: .semibold))
              .foregroundStyle(Theme.text)
              .lineLimit(1)
            Spacer(minLength: 0)
            Text(AgentText.age(of: record.updatedAt, at: now))
              .font(.system(size: 12))
              .foregroundStyle(Theme.textMuted)
              .fixedSize()
          }
          if !isEarlier, !preview.isEmpty {
            Text(preview)
              .font(.system(size: 13))
              .foregroundStyle(Theme.textSecondary)
              .lineLimit(1)
          }
          HStack(spacing: 8) {
            if !isEarlier { pill }
            Text("\(record.agentName) on \(record.host?.name ?? "a deleted host")")
              .font(.mono(11.5))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .card()
        .contentShape(Rectangle())
      }
    )
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .contextMenu {
      if !record.holderID.isEmpty {
        Button("Stop \(record.agentName)", systemImage: "stop.circle") {
          if record.phase.isBusy { confirmStop = true } else { stop() }
        }
      }
      Button("Remove from list", systemImage: "trash", role: .destructive) { model.remove(record) }
    }
    .stopAgentAlert(isPresented: $confirmStop, record: record, onStop: stop)
  }

  private func stop() {
    let session = model.agentSession(for: record)
    Task { await session?.stop() }
  }

  private var pill: some View {
    let (text, color, background) =
      if record.phase == .needsYou {
        ("needs you", Theme.accent, Theme.warnBG)
      } else if isOutdated {
        ("not connected", Theme.textSecondary, Theme.surfaceRaised)
      } else {
        ("working", Theme.blue, Theme.blueBG)
      }
    return Text(text)
      .font(.system(size: 11, weight: .semibold))
      .textCase(.uppercase)
      .tracking(0.6)
      .foregroundStyle(color)
      .padding(.horizontal, 7)
      .padding(.vertical, 3)
      .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(background))
      .fixedSize()
  }
}

extension View {
  /// Asks before an agent is stopped in the middle of something.
  ///
  /// - Parameters:
  ///   - isPresented: Whether the question is on screen.
  ///   - record: The agent's session.
  ///   - onStop: Runs if the user says yes.
  /// - Returns: The view with the question.
  func stopAgentAlert(
    isPresented: Binding<Bool>,
    record: AgentSessionRecord,
    onStop: @escaping () -> Void
  ) -> some View {
    alert(
      "Stop \(record.agentName)?",
      isPresented: isPresented,
      actions: {
        Button("Cancel", role: .cancel) {}
        Button("Stop", role: .destructive, action: onStop)
      },
      message: {
        Text(
          """
          It's still working on \(record.host?.name ?? "the server"). You can continue this \
          session later.
          """
        )
      }
    )
  }
}

#Preview {
  AgentsView()
    .previewEnvironment()
}
