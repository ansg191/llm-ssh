import Foundation
import SwiftData
import SwiftUI

/// The sheet for a new session with a coding agent: where, with whom, and in which folder.
///
/// The agent starts as soon as it's chosen, so that it can say which sessions it has saved.
struct NewAgentSessionView: View {
  private enum Route: Hashable { case resume, browse, agents }

  @Environment(AppModel.self)
  private var model
  @Environment(\.dismiss)
  private var dismiss
  @Query(sort: \HostRecord.name)
  private var hosts: [HostRecord]
  @State private var host: HostRecord?
  @State private var agentID: String?
  @State private var folder = "~"
  @State private var path: [Route] = []
  @State private var isStarting = false
  @State private var problem: String?

  private var draft: AgentSession? { model.agentDraft }

  private var agents: [CodingAgent] { host?.enabledAgents ?? [] }

  private var agent: CodingAgent? { agents.first { $0.id == agentID } ?? agents.first }

  private var shell: ShellSession? { host.map(model.shellSession) }

  var body: some View {
    NavigationStack(path: $path) {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          SectionLabel("Host")
          hostMenu
          if let host {
            SectionLabel("Agent").padding(.top, 8)
            if let agent {
              agentMenu(agent)
              SectionLabel("Folder").padding(.top, 8)
              folderField
              folders(of: host)
              resumeRow(agent, on: host)
            } else {
              noAgents(on: host)
            }
          }
          status
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
      }
      .scrollDismissesKeyboard(.interactively)
      .background(Theme.sheet)
      .safeAreaInset(edge: .bottom, spacing: 0) { if agent != nil { bottom } }
      .navigationTitle("New session")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
      }
      .navigationDestination(for: Route.self) { route in
        switch route {
        case .resume:
          if let draft { ResumeAgentView(draft: draft) }
        case .browse:
          if let draft {
            FolderBrowser(draft: draft, start: folder) { chosen in
              folder = chosen
              path = []
            }
          }
        case .agents:
          if let host { HostAgentsView(host: host) }
        }
      }
    }
    .editorSheetStyle()
    .modifier(OptionalHostKeyPrompt(shell: shell))
    .onAppear {
      if host == nil { choose(suggestedHost) }
    }
    .onChange(of: agent) { startDraft() }
    // The list of saved sessions has a choice of agents too.
    .onChange(of: draft?.agent.id) { if let id = draft?.agent.id { agentID = id } }
  }

  // MARK: Choosing

  /// The host with agents that was used last, or else the one that was used last of all.
  private var suggestedHost: HostRecord? {
    let withAgents = hosts.filter { !$0.enabledAgents.isEmpty }
    let recent = withAgents.max { lastUse(of: $0) < lastUse(of: $1) }
    return recent ?? hosts.max { lastUse(of: $0) < lastUse(of: $1) }
  }

  private func lastUse(of host: HostRecord) -> Date {
    (host.agentSessions ?? []).map(\.createdAt).max() ?? host.lastConnectedAt ?? .distantPast
  }

  private func choose(_ host: HostRecord?) {
    guard let host, host !== self.host else { return }
    self.host = host
    agentID = nil
    folder = host.agents.folders.first ?? "~"
    problem = nil
    startDraft()
  }

  private func startDraft() {
    guard let host else { return }
    if let agent {
      model.draftAgentSession(with: agent, on: host)
    } else {
      model.dropAgentDraft()
      // There may be some by now.
      if host.agents.all.isEmpty {
        let shell = model.shellSession(for: host)
        Task { await shell.lookForAgents() }
      }
    }
  }

  private var hostMenu: some View {
    Menu(
      content: {
        ForEach(hosts) { host in Button(host.name) { choose(host) } }
      },
      label: {
        PickerRow(title: host?.name ?? (hosts.isEmpty ? "Add a host first" : "Choose a host")) {
          Text(host?.badge ?? "–")
            .font(.mono(12, weight: .semibold))
            .foregroundStyle(host?.osFamily.tint.foreground ?? Theme.textMuted)
            .frame(width: 34, height: 34)
            .background(
              RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(host?.osFamily.tint.background ?? Theme.surfaceRaised)
            )
        }
      }
    )
    .buttonStyle(.plain)
    .disabled(hosts.isEmpty)
    .accessibilityLabel("Host")
    .accessibilityValue(host?.name ?? "None")
  }

  private func agentMenu(_ agent: CodingAgent) -> some View {
    Menu(
      content: {
        ForEach(agents) { agent in Button(agent.name) { agentID = agent.id } }
      },
      label: {
        PickerRow(title: agent.name) {
          Image(systemName: "chevron.left.chevron.right")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 34, height: 34)
            .background(
              RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surfaceRaised)
            )
        }
      }
    )
    .buttonStyle(.plain)
    .accessibilityLabel("Agent")
    .accessibilityValue(agent.name)
  }

  @ViewBuilder
  private func noAgents(on host: HostRecord) -> some View {
    let agents = host.agents
    VStack(alignment: .leading, spacing: 10) {
      if agents.all.isEmpty, shell?.isLookingForAgents == true {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small).tint(Theme.accent)
          Text("Looking for agents on \(host.name)…")
        }
      } else {
        Text(reasonWithoutAgents(on: host))
          .fixedSize(horizontal: false, vertical: true)
        Button("Agents on \(host.name)") { path.append(.agents) }
          .buttonStyle(.tern(.secondary))
      }
    }
    .font(.system(size: 14))
    .foregroundStyle(Theme.textSecondary)
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .card(radius: 14)
  }

  private func reasonWithoutAgents(on host: HostRecord) -> String {
    if host.agents.all.isEmpty {
      return """
        Tern hasn't found an agent on \(host.name). Install one there, such as opencode or fx, \
        or add one by its command.
        """
    }
    if host.effectiveIsProd {
      return "\(host.name) is a production host. Agents stay off there until you turn them on."
    }
    return "All agents on \(host.name) are off."
  }

  // MARK: Folder

  private var folderField: some View {
    HStack(spacing: 10) {
      Image(systemName: "folder").foregroundStyle(Theme.accent).accessibilityHidden(true)
      TextField("Folder", text: $folder, prompt: Text("~").foregroundStyle(Theme.textMuted))
        .font(.mono(14.5))
        .foregroundStyle(Theme.text)
        .plainTextInput()
        .submitLabel(.done)
      Button("Browse") { path.append(.browse) }
        .buttonStyle(.tern(.muted, height: 36, radius: 10, expand: false))
        .disabled(draft?.shell.phase != .connected)
    }
    .padding(.leading, 14)
    .padding(.trailing, 6)
    .frame(minHeight: 48)
    .card(radius: 14)
  }

  @ViewBuilder
  private func folders(of host: HostRecord) -> some View {
    let recent = host.agents.folders
    if !recent.isEmpty {
      FlowLayout(spacing: 8) {
        ForEach(recent.prefix(5), id: \.self) { path in
          let isSelected = path == folder
          Button(
            action: { folder = path },
            label: {
              Text(AgentText.folder(path, user: host.user))
                .font(.mono(12.5))
                .foregroundStyle(isSelected ? Theme.accent : Theme.textSecondary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .card(radius: 9, stroke: isSelected ? Theme.accent.opacity(0.55) : Theme.border)
            }
          )
          .buttonStyle(.plain)
          .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
      }
    }
  }

  // MARK: Resuming

  /// Offers the sessions that the agent has saved, if it can go on with them.
  @ViewBuilder
  private func resumeRow(_ agent: CodingAgent, on host: HostRecord) -> some View {
    if let draft,
      draft.isAttached,
      draft.state.canList,
      draft.state.canLoad,
      !(draft.hasAllSavedSessions && draft.savedSessions.isEmpty)
    {
      let count = draft.savedSessions.count
      Button(
        action: { path.append(.resume) },
        label: {
          HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
              Text("Resume a session")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.text)
              Text(
                count == 0
                  ? "Asking \(agent.name)…"
                  : "\(count)\(draft.hasAllSavedSessions ? "" : "+") with \(agent.name) on "
                    + host.name
              )
              .font(.system(size: 12.5))
              .foregroundStyle(Theme.textMuted)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(Theme.textMuted)
          }
          .padding(14)
          .card(radius: 14)
          .contentShape(Rectangle())
        }
      )
      .buttonStyle(.plain)
      .disabled(count == 0)
      .padding(.top, 8)
    }
  }

  // MARK: Starting

  /// How far the agent is, or what's wrong.
  @ViewBuilder
  private var status: some View {
    if let change = shell?.hostKeyChange {
      Text(
        """
        The host key of \(change.hostName) changed. Connect to it in the Hosts tab to review that.
        """
      )
      .font(.system(size: 13))
      .foregroundStyle(Theme.danger)
    } else if let problem = problem ?? draftProblem {
      VStack(alignment: .leading, spacing: 8) {
        Text(problem).fixedSize(horizontal: false, vertical: true)
        if draftProblem != nil || draft == nil {
          Button("Try again") { retry() }
            .buttonStyle(.tern(.secondary, height: 36, radius: 10, expand: false))
        }
      }
      .font(.system(size: 13))
      .foregroundStyle(Theme.danger)
    } else if let draft, !draft.isAttached {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small).tint(Theme.accent)
        if case .connecting(let step) = draft.shell.phase {
          Text(step)
        } else {
          Text("Starting \(draft.agent.name)…")
        }
      }
      .font(.system(size: 13))
      .foregroundStyle(Theme.textMuted)
    }
  }

  private var draftProblem: String? {
    guard let draft else {
      if case .failed(let reason)? = shell?.phase { return reason }
      return nil
    }
    guard case .interrupted(let interruption) = draft.link else { return nil }
    return switch interruption {
    case .lost(let reason), .notConnected(let reason), .failed(let reason): reason
    case .exited(let status, let complaint):
      "\(draft.agent.name) stopped. "
        + AgentText.exited(status: status, complaint: complaint, isSaved: false)
    case .elsewhere: "The host's address changed."
    case .taken: "\(draft.agent.name) is open on another device."
    }
  }

  private func retry() {
    problem = nil
    if let draft { draft.open() } else { startDraft() }
  }

  private var bottom: some View {
    VStack(spacing: 12) {
      if let host, let agent {
        Label(
          """
          \(agent.name) works as \(host.user) with its own login. It decides what to ask you \
          about. Tern's safety check doesn't review its commands.
          """,
          systemImage: "hand.raised"
        )
        .font(.system(size: 13))
        .foregroundStyle(Theme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      Button(action: start) {
        if isStarting {
          ProgressView().tint(Theme.onAccent)
        } else {
          Text("Start new session")
        }
      }
      .buttonStyle(.tern(.primary, height: 50))
      .disabled(draft?.isAttached != true || isStarting)
      .opacity(draft?.isAttached == true ? 1 : 0.5)
    }
    .padding(.horizontal, 20)
    .padding(.top, 12)
    .padding(.bottom, 12)
    .background(Theme.sheet)
  }

  private func start() {
    isStarting = true
    problem = nil
    let folder = folder.trimmingCharacters(in: .whitespaces)
    Task {
      do {
        try await model.startAgentSession(in: folder.isEmpty ? "~" : folder)
      } catch {
        problem = error.localizedDescription
      }
      isStarting = false
    }
  }
}

/// A row that opens a menu.
private struct PickerRow<Icon: View>: View {
  let title: String
  @ViewBuilder var icon: Icon

  var body: some View {
    HStack(spacing: 12) {
      icon
      Text(title)
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(Theme.text)
      Spacer(minLength: 0)
      Image(systemName: "chevron.up.chevron.down")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Theme.accent)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .card(radius: 14)
    .contentShape(Rectangle())
  }
}

/// Asks about host keys as long as a host is chosen.
private struct OptionalHostKeyPrompt: ViewModifier {
  let shell: ShellSession?

  func body(content: Content) -> some View {
    // The sheet's own state has to survive when the host changes, so the question is on the side.
    content.background { if let shell { Color.clear.hostKeyPrompt(for: shell) } }
  }
}

/// Folders on the server, one level at a time.
private struct FolderBrowser: View {
  let draft: AgentSession
  let start: String
  let onChoose: (String) -> Void
  @State private var folder: RemoteFolder?
  @State private var problem: String?
  @State private var isLoading = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if let folder {
          Text(folder.path)
            .font(.mono(13))
            .foregroundStyle(Theme.textSecondary)
            .textSelection(.enabled)
          GroupedCard {
            if folder.path != "/" {
              row("Up", systemImage: "arrow.up", to: parent(of: folder.path))
            }
            // Hidden ones are for programs. Their paths can still be typed.
            ForEach(folder.folders.filter { !$0.hasPrefix(".") }, id: \.self) { name in
              row(name, systemImage: "folder", to: child(name, of: folder.path))
            }
          }
          .disabled(isLoading)
          .opacity(isLoading ? 0.6 : 1)
        } else if problem == nil {
          ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
        }
        if let problem {
          Text(problem).font(.system(size: 13)).foregroundStyle(Theme.danger)
        }
      }
      .padding(20)
    }
    .background(Theme.sheet)
    .navigationTitle("Folder")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Choose") {
          if let folder { onChoose(folder.path) }
        }
        .disabled(folder == nil)
      }
    }
    .task {
      await load(start.isEmpty ? "~" : start)
      // What's in the field may not be there.
      if folder == nil { await load("~") }
    }
  }

  private func row(_ title: String, systemImage: String, to path: String) -> some View {
    Button(
      action: { Task { await load(path) } },
      label: {
        HStack(spacing: 12) {
          Image(systemName: systemImage).foregroundStyle(Theme.textMuted).frame(width: 20)
          Text(title).font(.mono(14)).foregroundStyle(Theme.text).lineLimit(1)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
    )
    .buttonStyle(.plain)
  }

  private func load(_ path: String) async {
    guard !isLoading else { return }
    isLoading = true
    defer { isLoading = false }
    do {
      folder = try await draft.browse(path)
      problem = nil
    } catch {
      problem = error.localizedDescription
    }
  }

  private func child(_ name: String, of path: String) -> String {
    path == "/" ? "/" + name : path + "/" + name
  }

  private func parent(of path: String) -> String {
    let parent = path.split(separator: "/").dropLast().joined(separator: "/")
    return "/" + parent
  }
}
