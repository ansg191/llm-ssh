import SwiftTerm
import SwiftUI

/// A live SSH session: terminal tabs, connection state, host key checks.
struct SessionView: View {
    let host: HostRecord
    @Bindable var session: ShellSession
    let assistant: TerminalSession
    @Environment(AppModel.self) private var model
    @State private var showAssistant = false

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            ForEach(session.tabs) { tab in
                let selected = tab.id == session.selectedTab?.id
                TerminalSurface(tab: tab)
                    .opacity(selected ? 1 : 0)
                    .allowsHitTesting(selected)
                    .accessibilityHidden(!selected)
            }
            ConnectionOverlay(session: session) {
                model.hostEditor = .edit(host)
            }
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
                tabSwitcher
                Button {
                    showAssistant = true
                } label: {
                    Image(systemName: "sparkle")
                }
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
        .sheet(item: $session.hostKeyPrompt, onDismiss: {
            session.answerHostKeyPrompt(trust: false)
        }) { prompt in
            HostKeyPromptView(prompt: prompt) { trust in
                session.answerHostKeyPrompt(trust: trust)
            }
        }
        .sheet(isPresented: $showAssistant) {
            AssistantView(session: assistant)
        }
        .onChange(of: session.selectedTabID) {
            session.selectedTab?.focus()
        }
        .onChange(of: session.phase) {
            if session.phase == .connected { session.selectedTab?.focus() }
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        switch session.phase {
        case .connected:
            Text("● \(KexPolicy.displayName(session.keyExchange ?? ""))")
                .foregroundStyle(Theme.success)
        case .connecting:
            Text("◌ connecting…").foregroundStyle(Theme.textMuted)
        case .idle:
            Text("○ not connected").foregroundStyle(Theme.textMuted)
        case .disconnected, .failed:
            Text("● disconnected").foregroundStyle(Theme.danger)
        }
    }

    private var tabSwitcher: some View {
        HStack(spacing: 6) {
            if session.tabs.count > 1 {
                ForEach(Array(session.tabs.enumerated()), id: \.element.id) { index, tab in
                    let selected = tab.id == session.selectedTab?.id
                    Button("\(index + 1)") { session.selectedTabID = tab.id }
                        .font(.mono(12, weight: .medium))
                        .foregroundStyle(selected ? Theme.text : Theme.textMuted)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.surfaceRaised : .clear))
                        .buttonStyle(.plain)
                        .accessibilityLabel("Tab \(index + 1): \(tab.title)")
                }
            }
            Button {
                session.newTab()
            } label: {
                Image(systemName: "plus")
            }
            .disabled(session.phase != .connected)
            .accessibilityLabel("New tab")
        }
    }

    private var sessionMenu: some View {
        Menu {
            Section("Connection") {
                if let kex = session.keyExchange {
                    Label("Key exchange: \(KexPolicy.displayName(kex)), not post-quantum", systemImage: "lock")
                }
                if let fingerprint = session.hostKeyFingerprint {
                    Label("Host key \(fingerprint)", systemImage: "checkmark.shield")
                }
                if let banner = session.serverBanner, !banner.isEmpty {
                    Label(banner, systemImage: "server.rack")
                }
            }
            if let tab = session.selectedTab, session.tabs.count > 1 {
                Button("Close tab", systemImage: "xmark") { session.close(tab) }
            }
            if session.isLive {
                Button("Disconnect", systemImage: "bolt.horizontal.circle", role: .destructive) {
                    session.disconnect()
                }
            } else {
                Button("Reconnect", systemImage: "arrow.clockwise") {
                    Task { await session.connect() }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Session")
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
                EmptyView()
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
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Image(systemName: "bolt.horizontal.circle")
                            .foregroundStyle(Theme.danger)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Disconnected")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.text)
                            Text(reason)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.textMuted)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button("Reconnect") { Task { await session.connect() } }
                            .buttonStyle(.tern(.primary, height: 36, radius: 10, expand: false))
                    }
                    .padding(14)
                    .card(radius: 14, fill: Theme.surface, stroke: Theme.border)
                    .padding(12)
                }
            }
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
            Text("Tern hasn't connected to \(prompt.address) before. Make sure this fingerprint matches the server's before you trust it.")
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
            Text("To check, run this on the server:\n\(Text("ssh-keygen -lf /etc/ssh/ssh_host_\(Self.fileStem(prompt.key.keyType))_key.pub").font(.mono(12)).foregroundStyle(Theme.accent))")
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
                Text("\(change.address) presented a different \(change.presented.keyType) key than the one you trusted. Someone may be intercepting this connection. Tern didn't sign in or send anything.")
                    .font(.system(size: 14.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                fingerprint("Trusted key", change.storedFingerprint, color: Theme.textMuted)
                fingerprint("Key presented now", change.presented.fingerprint, color: Theme.danger)
                Text("Only trust the new key if you know the server was reinstalled or its keys were rotated, and you've checked the new fingerprint on the server.")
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
        .confirmationDialog("Replace the trusted key for \(change.hostName)?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace and connect", role: .destructive, action: onReplace)
        } message: {
            Text("The old key is forgotten and \(change.presented.fingerprint) is trusted from now on.")
        }
    }

    private func fingerprint(_ label: String, _ value: String, color: SwiftUI.Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textMuted)
            Text(value)
                .font(.mono(13, weight: .medium))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
