import Accessibility
import Foundation
import SwiftTerm
import SwiftUI

#if canImport(UIKit)
  import UIKit
#else
  import AppKit
#endif

/// A live SSH session: terminal tabs, connection state, host key checks.
struct SessionView: View {
  let host: HostRecord
  @Bindable var session: ShellSession
  let assistant: AssistantSession
  @Environment(AppModel.self)
  private var model
  @State private var showAssistant = false
  @State private var keyboardVisible = false
  /// The command bar's natural height, so the key bar can take exactly its place.
  @State private var dockHeight: CGFloat = 62
  @FocusState private var askFocused: Bool

  var body: some View {
    VStack(spacing: 0) {
      if session.tabs.count > 1 {
        TabStrip(session: session)
      }
      ZStack {
        ForEach(session.tabs) { tab in
          let selected = tab.id == session.selectedTab?.id
          TerminalSurface(tab: tab)
            .padding(.horizontal, 6)
            .padding(.top, 2)
            .opacity(selected ? 1 : 0)
            .allowsHitTesting(selected)
            .accessibilityHidden(!selected)
        }
        ConnectionOverlay(session: session) {
          model.hostEditor = .edit(host)
        }
      }
      .overlay(alignment: .bottom) { NoticeToast(notice: session.notice) }
      #if os(iOS)
        bottomBars
      #else
        dock
      #endif
    }
    .background(Theme.background.ignoresSafeArea())
    #if os(iOS)
      .task {
        for await _ in NotificationCenter.default.notifications(
          named: UIResponder.keyboardWillShowNotification
        ) {
          keyboardVisible = true
        }
      }
      .task {
        for await _ in NotificationCenter.default.notifications(
          named: UIResponder.keyboardWillHideNotification
        ) {
          keyboardVisible = false
        }
      }
    #endif
    .onChange(of: assistant.awaitingApproval) {
      // The assistant is blocked until the user decides, so bring it back if it was closed.
      if assistant.awaitingApproval { showAssistant = true }
    }
    .navigationTitle(session.hostName)
    .toolbar {
      ToolbarItem(placement: .principal) {
        VStack(spacing: 2) {
          Text(session.hostName)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Theme.text)
          statusLine
        }
      }
      ToolbarItemGroup(placement: .primaryAction) {
        newTabButton
        Button(
          action: {
            showAssistant = true
          },
          label: {
            Image(systemName: "sparkle")
          }
        )
        .accessibilityLabel("Ask Tern")
        sessionMenu
      }
    }
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(.visible, for: .navigationBar)
      .toolbar(.hidden, for: .tabBar)
      .toolbarBackground(Theme.background, for: .navigationBar)
    #endif
    .hostKeyPrompt(for: session)
    .alert(
      "Close this tab?",
      isPresented: Binding(
        get: { session.closingTab != nil },
        set: { if !$0 { session.closingTab = nil } }
      ),
      presenting: session.closingTab,
      actions: { closing in
        Button("Cancel", role: .cancel) {}
        Button("Close tab", role: .destructive) { session.close(closing.tab) }
      },
      message: { closing in Text(closing.consequence) }
    )
    .onDisappear { session.dropCloseRequest() }
    .sheet(isPresented: $showAssistant) {
      AssistantView(assistant: assistant)
    }
    .onChange(of: showAssistant) {
      if showAssistant { session.selectedTab?.unfocus() } else { session.selectedTab?.focus() }
    }
    .onChange(of: session.selectedTabID) {
      if !showAssistant { session.selectedTab?.focus() }
    }
    .onChange(of: session.phase) {
      if session.phase == .connected, !showAssistant { session.selectedTab?.focus() }
    }
  }

  @ViewBuilder
  private var statusLine: some View {
    switch session.phase {
    case .connected:
      Text("● \(session.keyExchange?.displayName ?? "connected")")
        .foregroundStyle(Theme.success)
    case .connecting:
      Text("◌ connecting…").foregroundStyle(Theme.textMuted)
    case .idle:
      Text("○ not connected").foregroundStyle(Theme.textMuted)
    case .disconnected, .lost, .failed:
      Text("● disconnected").foregroundStyle(Theme.danger)
    }
  }

  #if os(iOS)
    /// The key bar and the command bar.
    ///
    /// Both stay mounted and are only shown or hidden: removing one changed the terminal's height,
    /// which resized it on the server, and focusing a command bar that wasn't mounted yet waited a
    /// frame. While the keyboard is up the two swap in a slot of the same height, so switching
    /// between the shell and the command bar never resizes the terminal.
    @ViewBuilder
    private var bottomBars: some View {
      let typingInShell = keyboardVisible && !askFocused
      let showKeyBar = !askFocused
      if session.phase == .connected, let tab = session.selectedTab {
        TerminalKeyBar(tab: tab) { askFocused = true }
          .id(tab.id)
          .frame(minHeight: typingInShell ? dockHeight : nil)
          .background(Theme.bar)
          .collapsed(!showKeyBar)
      }
      // While typing in the shell the command bar steps aside; the ✦ key brings it back.
      dock
        .onGeometryChange(
          for: CGFloat.self,
          of: {
            $0.size.height
          },
          action: { height in
            if height > 0 { dockHeight = height }
          }
        )
        .collapsed(typingInShell)
    }
  #endif

  private var dock: some View {
    CommandDock(
      assistant: assistant,
      focused: $askFocused,
      // Hand focus straight to the terminal. Clearing askFocused first made the keyboard
      // start to hide before the terminal took it back, a visible bounce; the focus state
      // follows on its own once the text field loses first responder.
      onShell: { session.selectedTab?.focus() },
      onInserted: { session.selectedTab?.focus() }
    )
  }

  private var newTabButton: some View {
    Button(
      action: {
        session.newTab()
      },
      label: {
        Image(systemName: "plus")
      }
    )
    .disabled(session.phase != .connected)
    .accessibilityLabel("New tab")
  }

  private var sessionMenu: some View {
    Menu(
      content: {
        Section("Connection") {
          if let kex = session.keyExchange {
            Label(
              """
              Key exchange: \(kex.displayName), \
              \(kex.isPostQuantum ? "post-quantum" : "not post-quantum")
              """,
              systemImage: "lock"
            )
          }
          if let fingerprint = session.hostKeyFingerprint {
            Label("Host key \(fingerprint)", systemImage: "checkmark.shield")
          }
          if let banner = session.serverBanner, !banner.isEmpty {
            Label(banner, systemImage: "server.rack")
          }
          if let tmux = session.tmuxForNewTabs {
            let kept = session.keptTabCount
            menuButton(
              "Persistent sessions on",
              detail: kept > 0 ? "\(tmux.label), \(KeptTabsText.count(kept))" : tmux.label,
              systemImage: "rectangle.split.2x1"
            ) {
              model.hostEditor = .edit(host)
            }
            .tint(Theme.success)
          }
        }
        if let tab = session.selectedTab, session.tabs.count > 1 || tab.tmuxSession != nil {
          menuButton(
            "Close tab",
            detail: tab.tmuxSession == nil ? nil : "Ends what's running in it",
            systemImage: "xmark"
          ) {
            Task { await session.requestClose(tab) }
          }
        }
        if session.isLive {
          menuButton(
            "Disconnect",
            detail: KeptTabsText.running(kept: session.keptTabCount, of: session.tabs.count),
            systemImage: "bolt.horizontal.circle",
            role: .destructive
          ) {
            session.disconnect()
          }
        } else {
          Button("Reconnect", systemImage: "arrow.clockwise") {
            Task { await session.connect() }
          }
        }
      },
      label: {
        Image(systemName: "ellipsis.circle")
      }
    )
    .accessibilityLabel("Session")
  }

  /// A menu item with a smaller second line.
  ///
  /// - Parameters:
  ///   - title: The first line.
  ///   - detail: The second line, or nil for none.
  ///   - systemImage: The name of the SF Symbol next to them.
  ///   - role: What kind of button it is, or nil for a plain one.
  ///   - action: Runs when the user picks the item.
  /// - Returns: The item.
  private func menuButton(
    _ title: String,
    detail: String?,
    systemImage: String,
    role: ButtonRole? = nil,
    action: @escaping () -> Void
  ) -> some View {
    Button(role: role, action: action) {
      Text(title)
      if let detail { Text(detail) }
      Image(systemName: systemImage)
    }
  }
}

/// Says something good for a moment, such as that tabs kept running.
struct NoticeToast: View {
  let notice: ShellSession.Notice?

  var body: some View {
    Group {
      if let notice {
        Label(
          title: { Text(notice.text).foregroundStyle(Theme.text) },
          icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success) }
        )
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .glassEffect(in: .capsule)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .transition(.opacity)
        .accessibilityElement(children: .combine)
      }
    }
    .animation(.default, value: notice)
    .allowsHitTesting(false)
    .onChange(of: notice) {
      guard let notice else { return }
      AccessibilityNotification.Announcement(notice.text).post()
    }
  }
}

extension View {
  /// Shows a server's key when Tern connects to it for the first time, and asks about it.
  ///
  /// - Parameter session: The session that connects to the server.
  /// - Returns: The view with the question.
  func hostKeyPrompt(for session: ShellSession) -> some View {
    modifier(HostKeyPromptSheet(session: session))
  }
}

private struct HostKeyPromptSheet: ViewModifier {
  @Bindable var session: ShellSession

  func body(content: Content) -> some View {
    content.sheet(
      item: $session.hostKeyPrompt,
      onDismiss: { session.answerHostKeyPrompt(trust: false) },
      content: { prompt in
        HostKeyPromptView(prompt: prompt) { trust in session.answerHostKeyPrompt(trust: trust) }
      }
    )
  }
}

extension View {
  /// Hides a view without removing it, so its state (and a text field's focus) survives.
  fileprivate func collapsed(_ isCollapsed: Bool) -> some View {
    frame(height: isCollapsed ? 0 : nil, alignment: .top)
      .clipped()
      .opacity(isCollapsed ? 0 : 1)
      .allowsHitTesting(!isCollapsed)
      .accessibilityHidden(isCollapsed)
  }
}

// MARK: - Terminal surface

#if canImport(UIKit)
  struct TerminalSurface: UIViewRepresentable {
    let tab: ShellTab

    func makeUIView(context: Context) -> SwiftTerm.TerminalView { tab.terminalView }

    func updateUIView(_ view: SwiftTerm.TerminalView, context: Context) {}
  }
#else
  struct TerminalSurface: NSViewRepresentable {
    let tab: ShellTab

    func makeNSView(context: Context) -> SwiftTerm.TerminalView { tab.terminalView }

    func updateNSView(_ view: SwiftTerm.TerminalView, context: Context) {}
  }
#endif

/// Open tabs, shown under the navigation bar once there's more than one.
private struct TabStrip: View {
  @Bindable var session: ShellSession

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(Array(session.tabs.enumerated()), id: \.element.id) { index, tab in
            chip(index: index, tab: tab).id(tab.id)
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
      }
      .onChange(of: session.selectedTabID) {
        if let id = session.selectedTabID {
          withAnimation { proxy.scrollTo(id) }
        }
      }
    }
    .background(Theme.bar)
    .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
  }

  private func chip(index: Int, tab: ShellTab) -> some View {
    let selected = tab.id == session.selectedTab?.id
    return HStack(spacing: 6) {
      Text("\(index + 1)")
        .font(.mono(12, weight: .semibold))
        .foregroundStyle(selected ? Theme.accent : Theme.textMuted)
      Text(tab.label)
        .font(.system(size: 13))
        .foregroundStyle(selected ? Theme.text : Theme.textSecondary)
        .lineLimit(1)
        .frame(maxWidth: 140)
      Image(systemName: "xmark")
        .font(.system(size: 10, weight: .bold))
        .foregroundStyle(Theme.textMuted)
        .frame(width: 20, height: 20)
    }
    .padding(.leading, 10)
    .padding(.trailing, 4)
    .frame(height: 30)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(selected ? Theme.surfaceRaised : Theme.surface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .stroke(selected ? Theme.accent.opacity(0.5) : Theme.border, lineWidth: 1)
    )
    .overlay {
      GeometryReader { chip in
        // One gesture for both. iOS widens the touch area of a small button to 44 points, which is
        // half of a tab with a short name.
        Color.clear
          .contentShape(Rectangle())
          .onTapGesture { location in
            if location.x > chip.size.width - 28 {
              close(tab)
            } else {
              session.selectedTabID = tab.id
            }
          }
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Tab \(index + 1): \(tab.label)")
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    .accessibilityAction { session.selectedTabID = tab.id }
    .accessibilityAction(named: "Close tab") { close(tab) }
  }

  private func close(_ tab: ShellTab) {
    Task { await session.requestClose(tab) }
  }
}

// MARK: - Connection states

struct ConnectionOverlay: View {
  @Bindable var session: ShellSession
  var onEditHost: () -> Void

  var body: some View {
    if let change = session.hostKeyChange {
      HostKeyChangedView(change: change) {
        Task { await session.replaceHostKey(change) }
      }
    } else {
      switch session.phase {
      case .connected:
        if let reason = session.reasonWithoutTerminal {
          bar(
            title: "No terminal",
            text: "\(reason) The connection stays for your coding agents.",
            systemImage: "terminal",
            color: Theme.textMuted,
            action: "New terminal"
          ) {
            session.reopenTerminal()
          }
        }
      case .connecting(let step):
        card {
          ProgressView().tint(Theme.accent)
          Text(step)
            .font(.system(size: 14))
            .foregroundStyle(Theme.textSecondary)
            .multilineTextAlignment(.center)
        }
      case .idle:
        card {
          Text("Not connected")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Theme.text)
          Button("Connect") { Task { await session.connect() } }
            .buttonStyle(.tern(.primary, height: 44, expand: false))
        }
      case .failed(let message):
        card {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 26))
            .foregroundStyle(Theme.danger)
          Text("Couldn't connect")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Theme.text)
          Text(message)
            .font(.system(size: 13.5))
            .foregroundStyle(Theme.textSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
          HStack(spacing: 10) {
            Button("Edit host", action: onEditHost)
              .buttonStyle(.tern(.secondary, height: 44))
            Button("Try again") { Task { await session.connect() } }
              .buttonStyle(.tern(.primary, height: 44))
          }
        }
      case .disconnected(let reason):
        disconnected(reason)
      case .lost(let reason):
        disconnected(
          KeptTabsText.lost(
            reason,
            kept: session.keptTabCount,
            of: session.tabs.count,
            on: session.hostName
          )
        )
      }
    }
  }

  private func disconnected(_ reason: String) -> some View {
    bar(
      title: "Disconnected",
      text: reason,
      systemImage: "bolt.horizontal.circle",
      color: Theme.danger,
      action: "Reconnect"
    ) {
      Task { await session.connect() }
    }
  }

  /// Returns a card at the bottom that leaves the terminal readable.
  ///
  /// - Parameters:
  ///   - title: The first line.
  ///   - text: What happened, below the title.
  ///   - systemImage: The name of the SF Symbol next to them.
  ///   - color: The color of the symbol.
  ///   - action: What the button says.
  ///   - onAction: Runs when the user taps the button.
  /// - Returns: The card.
  private func bar(
    title: String,
    text: String,
    systemImage: String,
    color: SwiftUI.Color,
    action: String,
    onAction: @escaping () -> Void
  ) -> some View {
    VStack {
      Spacer()
      HStack(spacing: 12) {
        Image(systemName: systemImage)
          .foregroundStyle(color)
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Theme.text)
          Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(Theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer()
        Button(action, action: onAction)
          .buttonStyle(.tern(.primary, height: 36, radius: 10, expand: false))
      }
      .padding(14)
      .card(radius: 14, fill: Theme.surface, stroke: Theme.border)
      .padding(12)
    }
  }

  private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    VStack(spacing: 14, content: content)
      .padding(22)
      .frame(maxWidth: 360)
      .card(radius: 16, fill: Theme.surface, stroke: Theme.border)
      .padding(24)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Theme.background.opacity(session.tabs.isEmpty ? 1 : 0.85))
  }
}

/// First connection to a server: show its key so the user can compare before trusting it.
struct HostKeyPromptView: View {
  let prompt: HostKeyPrompt
  var onAnswer: (Bool) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Image(systemName: "checkmark.shield")
        .font(.system(size: 30))
        .foregroundStyle(Theme.accent)
      Text("Trust this server?")
        .font(.system(size: 22, weight: .bold))
        .foregroundStyle(Theme.text)
      Text(
        """
        Tern hasn't connected to \(prompt.address) before. Make sure this fingerprint matches the \
        server's before you trust it.
        """
      )
      .font(.system(size: 14.5))
      .foregroundStyle(Theme.textSecondary)
      .fixedSize(horizontal: false, vertical: true)
      VStack(alignment: .leading, spacing: 6) {
        Text(prompt.key.keyType)
          .font(.mono(12))
          .foregroundStyle(Theme.textMuted)
        Text(prompt.key.fingerprint)
          .font(.mono(13.5, weight: .medium))
          .foregroundStyle(Theme.text)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .card(radius: 12)
      let command = Text(
        "ssh-keygen -lf /etc/ssh/ssh_host_\(Self.fileStem(prompt.key.keyType))_key.pub"
      )
      .font(.mono(12))
      .foregroundStyle(Theme.accent)
      Text("To check, run this on the server:\n\(command)")
        .font(.system(size: 13))
        .foregroundStyle(Theme.textMuted)
        .textSelection(.enabled)
      Spacer()
      Button("Trust and connect") { onAnswer(true) }
        .buttonStyle(.tern(.primary, height: 50))
      Button("Cancel") { onAnswer(false) }
        .buttonStyle(.tern(.secondary, height: 50))
    }
    .padding(24)
    .background(Theme.background)
    .interactiveDismissDisabled()
    .presentationDetents([.large])
    .preferredColorScheme(.dark)
  }

  static func fileStem(_ keyType: String) -> String {
    if keyType.hasPrefix("ecdsa") { return "ecdsa" }
    if keyType.contains("rsa") { return "rsa" }
    return "ed25519"
  }
}

/// The stored key no longer matches: possibly an attack, possibly a reinstalled server.
struct HostKeyChangedView: View {
  let change: HostKeyChange
  var onReplace: () -> Void
  @State private var confirmReplace = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        Image(systemName: "exclamationmark.octagon.fill")
          .font(.system(size: 34))
          .foregroundStyle(Theme.danger)
        Text("Host key changed")
          .font(.system(size: 22, weight: .bold))
          .foregroundStyle(Theme.text)
        Text(
          """
          \(change.address) presented a different key than the one you trusted. Someone may be \
          intercepting this connection. Tern didn't sign in or send anything.
          """
        )
        .font(.system(size: 14.5))
        .foregroundStyle(Theme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
        fingerprint("Trusted key", change.stored, color: Theme.textMuted)
        fingerprint("Key presented now", change.presented, color: Theme.danger)
        Text(
          """
          Only trust the new key if you know the server was reinstalled or its keys were rotated, \
          and you've checked the new fingerprint on the server.
          """
        )
        .font(.system(size: 13))
        .foregroundStyle(Theme.textMuted)
        .fixedSize(horizontal: false, vertical: true)
        Button("Trust the new key…") { confirmReplace = true }
          .buttonStyle(.tern(.destructive, height: 48))
      }
      .padding(22)
      .card(radius: 16, fill: Theme.dangerBG, stroke: Theme.dangerBorder)
      .padding(16)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Theme.background)
    .confirmationDialog(
      "Replace the trusted key for \(change.hostName)?",
      isPresented: $confirmReplace,
      titleVisibility: .visible,
      actions: {
        Button("Replace and connect", role: .destructive, action: onReplace)
      },
      message: {
        Text("The old key is forgotten and \(change.presented.fingerprint) is trusted from now on.")
      }
    )
  }

  private func fingerprint(
    _ label: String,
    _ key: PresentedHostKey,
    color: SwiftUI.Color
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("\(label) (\(key.keyType))").font(.system(size: 12, weight: .semibold)).foregroundStyle(
        Theme.textMuted
      )
      Text(key.fingerprint)
        .font(.mono(13, weight: .medium))
        .foregroundStyle(color)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
