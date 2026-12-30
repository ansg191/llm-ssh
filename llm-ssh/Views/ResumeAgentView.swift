import Foundation
import SwiftUI

/// The sessions that an agent has saved on the server, to go on with one.
struct ResumeAgentView: View {
  let draft: AgentSession
  @Environment(AppModel.self)
  private var model
  @State private var search = ""
  /// The folder whose sessions are shown, or nil for all.
  @State private var folder: String?

  private var user: String { draft.host.user }

  private var folders: [String] {
    Set(draft.savedSessions.map(\.folder)).sorted {
      $0.localizedStandardCompare($1) == .orderedAscending
    }
  }

  private var sessions: [SavedAgentSession] {
    let query = search.trimmingCharacters(in: .whitespaces)
    return draft.savedSessions.filter { session in
      (folder == nil || session.folder == folder)
        && (query.isEmpty || session.title?.localizedCaseInsensitiveContains(query) == true
          || session.folder.localizedCaseInsensitiveContains(query))
    }
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 10) {
        searchField
        filters
        let groups = Self.groups(of: sessions, now: .now)
        if groups.isEmpty {
          Text(draft.hasAllSavedSessions ? "No sessions match." : "Asking \(draft.agent.name)…")
            .font(.system(size: 14))
            .foregroundStyle(Theme.textMuted)
            .padding(.top, 12)
        }
        ForEach(groups, id: \.title) { group in
          SectionLabel(group.title).padding(.top, 8)
          GroupedCard {
            ForEach(group.sessions) { row($0) }
          }
        }
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 12)
    }
    .scrollDismissesKeyboard(.interactively)
    .background(Theme.sheet)
    .navigationTitle("Resume a session")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      ToolbarItem(placement: .principal) {
        VStack(spacing: 1) {
          Text("Resume a session")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Theme.text)
          Text(draft.shell.hostName).font(.system(size: 11.5)).foregroundStyle(Theme.textMuted)
        }
        .accessibilityElement(children: .combine)
      }
    }
  }

  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").foregroundStyle(Theme.textMuted)
        .accessibilityHidden(true)
      TextField(
        "Search sessions",
        text: $search,
        prompt: Text("Search sessions").foregroundStyle(Theme.textMuted)
      )
      .font(.system(size: 15))
      .foregroundStyle(Theme.text)
      .plainTextInput()
    }
    .padding(.horizontal, 12)
    .frame(minHeight: 44)
    .card(radius: 12)
  }

  private var filters: some View {
    HStack(spacing: 8) {
      let agents = draft.host.enabledAgents
      Menu(
        content: {
          ForEach(agents) { agent in
            Button(agent.name) { model.draftAgentSession(with: agent, on: draft.host) }
          }
        },
        label: { filterLabel(draft.agent.name) }
      )
      .disabled(agents.count < 2)
      .accessibilityLabel("Agent")
      .accessibilityValue(draft.agent.name)
      Menu(
        content: {
          Button("All folders") { folder = nil }
          ForEach(folders, id: \.self) { path in
            Button(AgentText.folder(path, user: user)) { folder = path }
          }
        },
        label: { filterLabel(folder.map { AgentText.folder($0, user: user) } ?? "All folders") }
      )
      .accessibilityLabel("Folder")
      .accessibilityValue(folder ?? "All folders")
      Spacer(minLength: 0)
    }
    .buttonStyle(.plain)
  }

  private func filterLabel(_ title: String) -> some View {
    HStack(spacing: 5) {
      Text(title).lineLimit(1).truncationMode(.head)
      Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
    }
    .font(.system(size: 13.5))
    .foregroundStyle(Theme.textSecondary)
    .padding(.horizontal, 12)
    .frame(minHeight: 36)
    .card(radius: 10)
    .contentShape(Rectangle())
  }

  private func row(_ session: SavedAgentSession) -> some View {
    Button(
      action: { model.resumeAgentSession(session) },
      label: {
        HStack(spacing: 12) {
          VStack(alignment: .leading, spacing: 3) {
            Text(session.title?.nonEmpty ?? "Untitled")
              .font(.system(size: 15, weight: .medium))
              .foregroundStyle(Theme.text)
              .lineLimit(1)
            Text(AgentText.folder(session.folder, user: user))
              .font(.mono(12))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
              .truncationMode(.head)
          }
          Spacer(minLength: 0)
          if let date = session.date {
            Text(Self.day(of: date, now: .now))
              .font(.system(size: 12.5))
              .foregroundStyle(Theme.textMuted)
              .fixedSize()
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
      }
    )
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
  }

  /// Groups sessions by when they were last used, the latest first.
  ///
  /// - Parameters:
  ///   - sessions: The sessions to group.
  ///   - now: The time that "This week" is about.
  ///   - calendar: The calendar that says when a week starts.
  /// - Returns: The groups that have sessions, with their titles.
  static func groups(
    of sessions: [SavedAgentSession],
    now: Date,
    calendar: Calendar = .current
  ) -> [(title: String, sessions: [SavedAgentSession])] {
    let dated = sessions.map { (session: $0, date: $0.date ?? .distantPast) }
      .sorted { $0.date > $1.date }
    let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now
    let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: thisWeek) ?? thisWeek
    let groups = [
      ("This week", dated.filter { $0.date >= thisWeek }),
      ("Last week", dated.filter { $0.date >= lastWeek && $0.date < thisWeek }),
      ("Earlier", dated.filter { $0.date < lastWeek }),
    ]
    return groups.filter { !$0.1.isEmpty }.map { ($0.0, $0.1.map(\.session)) }
  }

  /// Says when a session was last used, such as "Yesterday", "Monday" or "Dec 24".
  ///
  /// - Parameters:
  ///   - date: When it was last used.
  ///   - now: The time to compare with.
  ///   - calendar: The calendar that says when a day starts.
  /// - Returns: The time for today, or else the day.
  static func day(of date: Date, now: Date, calendar: Calendar = .current) -> String {
    let days =
      calendar.dateComponents(
        [.day],
        from: calendar.startOfDay(for: date),
        to: calendar.startOfDay(for: now)
      ).day ?? 0
    return switch days {
    case ...0: date.formatted(date: .omitted, time: .shortened)
    case 1: "Yesterday"
    case 2..<7: date.formatted(.dateTime.weekday(.wide))
    default: date.formatted(.dateTime.month(.abbreviated).day())
    }
  }
}
