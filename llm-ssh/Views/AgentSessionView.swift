import Foundation
import SwiftUI

/// The conversation with a coding agent.
struct AgentSessionView: View {
  @Bindable var session: AgentSession
  @Environment(AppModel.self)
  private var model
  @State private var showOptions = false
  @State private var confirmStop = false
  /// Whether the end of the conversation stays in view, which it does until the user scrolls up.
  @State private var followsEnd = true
  @State private var position = ScrollPosition(idType: AgentSegment.ID.self, edge: .bottom)
  /// The first segment to show once the user has scrolled up, or nil to leave that to the end.
  @State private var firstShown: Int?
  @FocusState private var isWriting: Bool

  private var agentName: String { session.agent.name }

  private var hostName: String { session.shell.hostName }

  var body: some View {
    GeometryReader { geometry in content(height: geometry.size.height) }
      .background(Theme.background.ignoresSafeArea())
      .navigationTitle(session.displayTitle)
      .toolbar {
        ToolbarItem(placement: .principal) {
          VStack(spacing: 2) {
            Text(session.displayTitle)
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(Theme.text)
              .lineLimit(1)
            Text("\(agentName) on \(hostName)")
              .font(.system(size: 11.5))
              .foregroundStyle(Theme.textMuted)
              .lineLimit(1)
          }
          .frame(maxWidth: 250)
          .accessibilityElement(children: .combine)
        }
        ToolbarItem(placement: .primaryAction) { menu }
      }
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(Theme.background, for: .navigationBar)
      #endif
      .hostKeyPrompt(for: session.shell)
      .sheet(isPresented: $showOptions) { AgentOptionsView(session: session) }
      .onAppear { session.lastShown = .now }
      .onDisappear { session.lastShown = .now }
      .modifier(StopAlert(session: session, isPresented: $confirmStop))
  }

  /// The whole screen.
  ///
  /// - Parameter height: How much room there is, without the keyboard.
  /// - Returns: The view.
  private func content(height: CGFloat) -> some View {
    VStack(spacing: 0) {
      detailBar
      if let change = session.shell.hostKeyChange {
        HostKeyChangedView(change: change) {
          Task {
            await session.shell.replaceHostKey(change)
            session.open()
          }
        }
      } else if session.state.problem?.kind == .signIn {
        AgentSignInView(session: session)
      } else {
        conversation
      }
      // The bars above and below the card take about this much.
      bottom(cardHeight: height - 120)
    }
  }

  // MARK: Around the conversation

  /// Where the agent works, and how.
  private var detailBar: some View {
    HStack(spacing: 8) {
      if !session.folder.isEmpty {
        Image(systemName: "folder")
          .font(.system(size: 12))
          .foregroundStyle(Theme.textMuted)
        Text(AgentText.folder(session.folder, user: session.host.user))
          .font(.mono(12))
          .foregroundStyle(Theme.textSecondary)
          .lineLimit(1)
          .truncationMode(.head)
          .accessibilityLabel("Folder \(session.folder)")
      }
      Spacer(minLength: 8)
      if !session.options.isEmpty {
        Button(
          action: { showOptions = true },
          label: {
            HStack(spacing: 4) {
              Text(optionSummary)
                .lineLimit(1)
              Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12.5))
            .foregroundStyle(Theme.textSecondary)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
          }
        )
        .buttonStyle(.plain)
        .accessibilityLabel("Mode and model")
        .accessibilityValue(optionSummary)
      }
    }
    .padding(.horizontal, 14)
    .frame(minHeight: 44)
    .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
  }

  private var optionSummary: String {
    let main = session.options.filter { $0.category == .mode || $0.category == .model }
    let shown = main.isEmpty ? Array(session.options.prefix(1)) : main
    return shown.sorted { $0.category == .mode && $1.category != .mode }
      .map(\.valueName).joined(separator: ", ")
  }

  private var menu: some View {
    Menu(
      content: {
        if !session.options.isEmpty || session.usage != nil {
          Button("Mode and model", systemImage: "slider.horizontal.3") { showOptions = true }
        }
        Button("Open a terminal on \(hostName)", systemImage: "terminal") {
          model.selectedTab = .hosts
          model.hostPath = []
          model.open(session.host)
        }
        if session.isRunning {
          Button("Stop \(agentName)", systemImage: "stop.circle", role: .destructive) {
            if session.state.phase.isBusy {
              confirmStop = true
            } else {
              Task { await session.stop() }
            }
          }
        }
      },
      label: { Image(systemName: "ellipsis.circle") }
    )
    .accessibilityLabel("Session")
  }

  // MARK: The conversation

  private var conversation: some View {
    let segments = AgentSegment.all(of: session.items)
    let first = min(firstShown ?? .max, AgentSegment.firstShown(of: segments.count))
    return ScrollView {
      // Not a lazy one. It would guess the heights of what it hasn't shown yet, and the
      // conversation would jump or even leave the screen whenever it finds out more.
      VStack(alignment: .leading, spacing: 12) {
        if first > 0 {
          Button("Show earlier messages") {
            firstShown = max(0, first - 60)
            // The others stay where they are.
            position.scrollTo(id: segments[first].id, anchor: .top)
          }
          .font(.system(size: 13))
          .foregroundStyle(Theme.accent)
          .buttonStyle(.plain)
          .frame(maxWidth: .infinity, minHeight: 36)
        }
        ForEach(segments[first...]) { segment in
          AgentSegmentView(segment: segment, session: session)
        }
        activity
      }
      .scrollTargetLayout()
      .padding(14)
      .frame(maxWidth: 760, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
    .defaultScrollAnchor(.bottom)
    // What the user reads stays where it is.
    .defaultScrollAnchor(followsEnd ? .bottom : .top, for: .sizeChanges)
    .scrollPosition($position)
    .scrollDismissesKeyboard(.interactively)
    .overlay {
      if session.items.isEmpty { empty }
    }
    .overlay(alignment: .bottom) { NoticeToast(notice: session.notice) }
    .onScrollPhaseChange { oldPhase, newPhase, context in
      if newPhase == .interacting {
        if firstShown == nil { firstShown = first }
        followsEnd = false
      } else if newPhase == .idle, oldPhase != .animating {
        let geometry = context.geometry
        followsEnd = geometry.visibleRect.maxY >= geometry.contentSize.height - 40
        if followsEnd { firstShown = nil }
      }
    }
    .onChange(of: isWriting) { if isWriting { showEnd() } }
  }

  /// Goes to the end of the conversation, and stays there.
  private func showEnd() {
    guard !followsEnd else { return }
    followsEnd = true
    firstShown = nil
    withAnimation { position.scrollTo(edge: .bottom) }
  }

  /// What goes on after the last item.
  @ViewBuilder
  private var activity: some View {
    if session.state.phase == .working, session.isAttached, !isShowingProgress {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small).tint(Theme.accent)
        Text("Working…")
          .font(.system(size: 13))
          .foregroundStyle(Theme.textMuted)
      }
      .accessibilityElement(children: .combine)
    }
    if let finishedAt = session.finishedAt {
      TimelineView(.everyMinute) { _ in
        Text("Finished \(finishedAt, format: .relative(presentation: .numeric))")
          .font(.system(size: 12))
          .foregroundStyle(Theme.textMuted)
      }
    }
  }

  /// Whether the last item already says that something goes on.
  private var isShowingProgress: Bool {
    switch session.items.last?.content {
    case .tool(let tool): tool.status == .running
    case .thought: true
    default: false
    }
  }

  @ViewBuilder
  private var empty: some View {
    VStack(spacing: 14) {
      if let step {
        ProgressView().tint(Theme.accent)
        Text(step)
          .font(.system(size: 14))
          .foregroundStyle(Theme.textSecondary)
      } else if session.state.phase == .ready {
        Text("\(agentName) is ready")
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(Theme.text)
        Text(
          session.isKept
            ? "Tell it what to do. It goes on without you."
            : "Tell it what to do. It goes on without you, as long as Tern stays connected."
        )
        .font(.system(size: 14))
        .foregroundStyle(Theme.textSecondary)
      }
    }
    .multilineTextAlignment(.center)
    .padding(32)
    .accessibilityElement(children: .combine)
  }

  /// What Tern waits for before there's a conversation to show, or nil if that's over.
  private var step: String? {
    switch session.link {
    case .off, .interrupted: return nil
    case .connecting:
      if case .connecting(let step) = session.shell.phase { return step }
      return "Starting \(agentName)…"
    case .attached:
      switch session.state.phase {
      case .starting: return "Starting \(agentName)…"
      case .opening:
        return session.currentSessionID == nil ? "Starting a session…" : "Loading the conversation…"
      default: return nil
      }
    }
  }

  // MARK: Below the conversation

  /// What the agent wants, what waits for it, and where the user writes.
  ///
  /// - Parameter cardHeight: How high a question may get.
  /// - Returns: The view.
  private func bottom(cardHeight: CGFloat) -> some View {
    VStack(spacing: 0) {
      banner
      if let permission = session.permissions.first, session.isAttached {
        AgentPermissionCard(
          permission: permission,
          agentName: agentName,
          count: session.permissions.count,
          maxHeight: cardHeight
        ) { option in
          session.answer(permission, with: option)
        }
        .id(permission.id)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
      }
      queue
      AgentInputBar(session: session, isWriting: $isWriting, onSend: showEnd)
    }
    .frame(maxWidth: 760)
    .frame(maxWidth: .infinity)
    .background(alignment: .bottom) { Theme.bar.frame(height: 1).ignoresSafeArea() }
  }

  /// The messages that wait for the end of the turn.
  @ViewBuilder
  private var queue: some View {
    if !session.queue.isEmpty {
      VStack(alignment: .trailing, spacing: 6) {
        ForEach(session.queue) { message in
          HStack(spacing: 8) {
            Text(message.text)
              .font(.system(size: 14))
              .foregroundStyle(Theme.textSecondary)
              .lineLimit(2)
            Button("Take back", systemImage: "xmark") { session.unqueue(message) }
              .labelStyle(.iconOnly)
              .font(.system(size: 11, weight: .bold))
              .foregroundStyle(Theme.textMuted)
              .frame(width: 28, height: 28)
              .contentShape(Rectangle())
              .buttonStyle(.plain)
          }
          .padding(.leading, 12)
          .padding(.trailing, 4)
          .padding(.vertical, 4)
          .card(radius: 14, fill: Theme.surface, dashed: true)
        }
        // iOS doesn't let Tern do it in the background.
        Text(
          session.isAttached
            ? "Sent when \(agentName) is done and Tern is open" : "Sent once Tern is connected"
        )
        .font(.system(size: 11.5))
        .foregroundStyle(Theme.textMuted)
      }
      .frame(maxWidth: .infinity, alignment: .trailing)
      .padding(.horizontal, 12)
      .padding(.bottom, 10)
    }
  }

  @ViewBuilder
  private var banner: some View {
    if let problem = session.state.problem, problem.kind != .signIn, session.isAttached {
      AgentBanner(
        title: problemTitle(problem),
        text: problemText(problem),
        systemImage: "exclamationmark.triangle",
        action: problem.kind == .unsupported ? nil : "Try again"
      ) {
        Task { await session.restart() }
      }
    }
    switch session.link {
    case .connecting, .attached: EmptyView()
    case .off:
      AgentBanner(
        title: "\(agentName) isn't running",
        text: "Your conversation is saved on the server.",
        systemImage: "pause.circle",
        action: "Continue"
      ) {
        session.open()
      }
    case .interrupted(let interruption): banner(for: interruption)
    }
  }

  @ViewBuilder
  private func banner(for interruption: AgentSession.Interruption) -> some View {
    switch interruption {
    case .lost(let reason):
      AgentBanner(
        title: "Disconnected",
        text: AgentText.lost(
          reason,
          agent: agentName,
          host: hostName,
          isKept: session.isKept,
          wasBusy: session.state.phase.isBusy
        ),
        systemImage: "bolt.horizontal.circle",
        action: "Reconnect"
      ) {
        session.open()
      }
    case .notConnected(let reason):
      if session.shell.hostKeyChange == nil {
        AgentBanner(
          title: "Couldn't connect",
          text: reason,
          systemImage: "exclamationmark.triangle",
          action: "Try again"
        ) {
          session.open()
        }
      }
    case .failed(let reason):
      AgentBanner(
        title: "Couldn't reach \(agentName)",
        text: reason,
        systemImage: "exclamationmark.triangle",
        action: "Try again"
      ) {
        session.open()
      }
    case .exited(let status, let complaint):
      AgentBanner(
        title: "\(agentName) stopped",
        text: AgentText.exited(
          status: status,
          complaint: complaint,
          isSaved: session.state.canLoad && session.currentSessionID != nil
        ),
        systemImage: "exclamationmark.triangle",
        action: "Restart"
      ) {
        Task { await session.restart() }
      }
    case .elsewhere(let address):
      AgentBanner(
        title: "\(agentName) runs somewhere else",
        text: """
          This session is on \(address), and \(hostName) now goes to \(session.host.address). \
          Change the host's address to get back to it.
          """,
        systemImage: "arrow.triangle.branch",
        action: "Edit host"
      ) {
        model.hostEditor = .edit(session.host)
        model.selectedTab = .hosts
      }
    case .taken:
      AgentBanner(
        title: "Open on another device",
        text: "\(agentName) can only talk to one Tern at a time.",
        systemImage: "ipad.and.iphone",
        action: "Continue here"
      ) {
        session.open()
      }
    }
  }

  private func problemTitle(_ problem: AgentState.Problem) -> String {
    switch problem.kind {
    case .busy: "This session is open somewhere else"
    case .unsupported: "Tern can't talk to this \(agentName)"
    case .signIn, .failed: "\(agentName) couldn't open the session"
    }
  }

  private func problemText(_ problem: AgentState.Problem) -> String {
    switch problem.kind {
    case .busy: "Close it there first. \(AgentText.oneLine(problem.message))"
    case .unsupported: "It speaks another version of ACP. Update it or Tern."
    case .signIn, .failed: AgentText.oneLine(problem.message)
    }
  }
}

/// `stopAgentAlert` for a session that may not have a record.
private struct StopAlert: ViewModifier {
  let session: AgentSession
  @Binding var isPresented: Bool

  func body(content: Content) -> some View {
    if let record = session.record {
      content.stopAgentAlert(isPresented: $isPresented, record: record) {
        Task { await session.stop() }
      }
    } else {
      content
    }
  }
}

/// Says what's wrong with a session, and offers a way out.
private struct AgentBanner: View {
  let title: String
  let text: String
  let systemImage: String
  /// What the button says, or nil for none.
  let action: String?
  let onAction: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: systemImage)
        .foregroundStyle(systemImage == "pause.circle" ? Theme.textMuted : Theme.danger)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(Theme.text)
        Text(text)
          .font(.system(size: 12.5))
          .foregroundStyle(Theme.textMuted)
          .lineLimit(6)
          .fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 0)
      if let action {
        Button(action, action: onAction)
          .buttonStyle(.tern(.primary, height: 36, radius: 10, expand: false))
          .fixedSize()
      }
    }
    .padding(14)
    .card(radius: 14)
    .padding(.horizontal, 12)
    .padding(.bottom, 12)
  }
}

/// Explains how to sign in to an agent, which happens in a terminal.
private struct AgentSignInView: View {
  let session: AgentSession
  @Environment(AppModel.self)
  private var model

  private var name: String { session.agent.name }

  private var hostName: String { session.shell.hostName }

  /// The command that signs in, if anybody knows one.
  private var command: String? {
    if let command = session.agent.loginCommand { return command }
    guard let way = session.state.signIn.first, !way.arguments.isEmpty else { return nil }
    let arguments = way.arguments.map { argument in
      let isPlain = argument.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
      return isPlain ? argument : ShellSession.shellQuote(argument)
    }
    return ([session.agent.command] + arguments).joined(separator: " ")
  }

  var body: some View {
    ScrollView {
      VStack(spacing: 12) {
        Image(systemName: "key")
          .font(.system(size: 30))
          .foregroundStyle(Theme.accent)
          .accessibilityHidden(true)
        Text("\(name) isn't signed in on \(hostName)")
          .font(.system(size: 20, weight: .bold))
          .foregroundStyle(Theme.text)
        Text("Sign in once in a terminal. The login stays on the server, and Tern never sees it.")
          .font(.system(size: 14.5))
          .foregroundStyle(Theme.textSecondary)
        if let command {
          Text(AgentText.visible(command))
            .font(.mono(13))
            .foregroundStyle(Theme.text)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        }
        // It may be about something that signing in doesn't solve, such as an API key.
        if let message = session.state.problem?.message, !message.isEmpty {
          Text("\(name) says: \(AgentText.oneLine(message))")
            .font(.system(size: 13))
            .foregroundStyle(Theme.textMuted)
        }
        VStack(spacing: 10) {
          Button("Open a terminal on \(hostName)") { model.type(command ?? "", on: session.host) }
            .buttonStyle(.tern(.primary, height: 48))
          Button("I've signed in, try again") { Task { await session.restart() } }
            .buttonStyle(.tern(.secondary, height: 48))
        }
        .padding(.top, 10)
      }
      .multilineTextAlignment(.center)
      .padding(.horizontal, 28)
      .padding(.vertical, 40)
      .frame(maxWidth: 480)
      .frame(maxWidth: .infinity)
      .containerRelativeFrame(.vertical, alignment: .center) { height, _ in height }
    }
    .scrollBounceBehavior(.basedOnSize)
  }
}

/// Where the user writes to the agent.
private struct AgentInputBar: View {
  @Bindable var session: AgentSession
  @FocusState.Binding var isWriting: Bool
  let onSend: () -> Void
  @Environment(\.horizontalSizeClass)
  private var sizeClass

  private var isEmpty: Bool {
    session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// Whether the session is far enough to write to it.
  private var canSend: Bool { !isEmpty && session.state.problem == nil }

  var body: some View {
    HStack(alignment: .bottom, spacing: 8) {
      commands
      TextField(
        "Message \(session.agent.name)",
        text: $session.draft,
        prompt: Text("Message \(session.agent.name)…").foregroundStyle(Theme.textMuted),
        axis: .vertical
      )
      .lineLimit(1...6)
      .font(.system(size: 15))
      .foregroundStyle(Theme.text)
      .focused($isWriting)
      .padding(.horizontal, 12)
      .padding(.vertical, 11)
      .frame(minHeight: 44)
      .card(radius: 12, stroke: isWriting ? Theme.accent : Theme.border)
      if session.state.phase.isBusy, session.isAttached, isEmpty {
        barButton("Stop", systemImage: "stop.fill", size: 13, color: Theme.text) {
          session.cancel()
        }
        .background(
          RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceRaised)
        )
      } else {
        barButton("Send", systemImage: "arrow.up", size: 17, color: Theme.onAccent) {
          session.send(session.draft)
          session.draft = ""
          onSend()
          // On a phone, the keyboard would hide most of what the agent does now.
          if sizeClass == .compact { isWriting = false }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent))
        .opacity(canSend ? 1 : 0.5)
        .disabled(!canSend)
      }
    }
    .padding(.horizontal, 12)
    .padding(.top, 8)
    .padding(.bottom, 10)
    .background(Theme.bar.ignoresSafeArea(edges: .bottom))
    .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
  }

  /// The agent's own commands, which start a message.
  private var commands: some View {
    Menu(
      content: {
        ForEach(session.commands, id: \.name) { command in
          Button(
            action: {
              session.draft = "/\(command.name) "
              isWriting = true
            },
            label: {
              Text("/\(command.name)")
              Text(command.description)
            }
          )
        }
      },
      label: {
        Text("/")
          .font(.mono(16, weight: .semibold))
          .foregroundStyle(Theme.textMuted)
          .frame(width: 44, height: 44)
          .card(radius: 12)
      }
    )
    .buttonStyle(.plain)
    .disabled(session.commands.isEmpty)
    .accessibilityLabel("Agent commands")
  }

  private func barButton(
    _ title: String,
    systemImage: String,
    size: CGFloat,
    color: Color,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.system(size: size, weight: .semibold))
        .foregroundStyle(color)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title)
  }
}
