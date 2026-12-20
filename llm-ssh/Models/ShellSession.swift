import Foundation
import NIOCore
import NIOSSH
import Observation
import SwiftData
import SwiftTerm
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// One terminal tab: a shell channel plus the SwiftTerm view that renders it.
///
/// The tab owns its view, so the screen and scrollback survive navigating away and back.
@Observable
final class ShellTab: Identifiable {
    let id = UUID()
    var title: String
    private(set) var isRunning = false

    @ObservationIgnored let terminalView: SwiftTerm.TerminalView
    @ObservationIgnored fileprivate var shell: SSHShell?
    @ObservationIgnored fileprivate weak var session: ShellSession?

    init(title: String) {
        self.title = title
        terminalView = SwiftTerm.TerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        TerminalStyle.apply(to: terminalView)
        terminalView.terminalDelegate = self
    }

    var columns: Int { terminalView.getTerminal().cols }
    var rows: Int { terminalView.getTerminal().rows }

    fileprivate func attach(_ shell: SSHShell) {
        self.shell = shell
        isRunning = true
    }

    fileprivate func detach() {
        shell = nil
        isRunning = false
    }

    func receive(_ bytes: [UInt8]) {
        terminalView.feed(byteArray: bytes[...])
    }

    /// Prints a dim status line, e.g. "[disconnected]".
    func note(_ text: String) {
        terminalView.feed(text: "\r\n\u{1B}[2m[\(text)]\u{1B}[0m\r\n")
    }

    func focus() {
        #if canImport(UIKit)
        _ = terminalView.becomeFirstResponder()
        #else
        terminalView.window?.makeFirstResponder(terminalView)
        #endif
    }
}

extension ShellTab: TerminalViewDelegate {
    func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        shell?.write(data)
    }

    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        shell?.resize(columns: newCols, rows: newRows)
    }

    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {
        if !title.isEmpty { self.title = title }
    }

    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    func bell(source: SwiftTerm.TerminalView) {}
    func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}

    func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
        if let text = String(data: content, encoding: .utf8) { Clipboard.copy(text) }
    }

    /// Remote programs can't read the clipboard: OSC 52 reads are a data-exfiltration channel.
    func clipboardRead(source: SwiftTerm.TerminalView) -> Data? { nil }

    /// Links from the remote side are not opened automatically.
    func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {}
}

/// Colors and font matching the app theme.
enum TerminalStyle {
    static func apply(to view: SwiftTerm.TerminalView) {
        #if canImport(UIKit)
        view.nativeBackgroundColor = UIColor(red: 0x0B / 255, green: 0x0D / 255, blue: 0x10 / 255, alpha: 1)
        view.nativeForegroundColor = UIColor(red: 0xE6 / 255, green: 0xE8 / 255, blue: 0xEB / 255, alpha: 1)
        view.caretColor = UIColor(red: 0xF5 / 255, green: 0xB4 / 255, blue: 0x54 / 255, alpha: 1)
        view.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        view.keyboardAppearance = .dark
        #else
        view.nativeBackgroundColor = NSColor(red: 0x0B / 255, green: 0x0D / 255, blue: 0x10 / 255, alpha: 1)
        view.nativeForegroundColor = NSColor(red: 0xE6 / 255, green: 0xE8 / 255, blue: 0xEB / 255, alpha: 1)
        view.caretColor = NSColor(red: 0xF5 / 255, green: 0xB4 / 255, blue: 0x54 / 255, alpha: 1)
        view.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        #endif
    }
}

/// A server key waiting for the user's trust decision (first connection).
struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let hostName: String
    let address: String
    let key: PresentedHostKey
    fileprivate let continuation: CheckedContinuation<Void, Error>
}

/// A server whose key no longer matches the stored one.
struct HostKeyChange: Identifiable, Equatable {
    let id = UUID()
    let hostName: String
    let address: String
    let identity: String
    let storedFingerprint: String
    let presented: PresentedHostKey

    static func == (lhs: HostKeyChange, rhs: HostKeyChange) -> Bool { lhs.id == rhs.id }
}

/// A live (or reconnectable) SSH session to one saved host.
@Observable
final class ShellSession {
    enum Phase: Equatable {
        case idle
        case connecting(String)
        case connected
        case disconnected(String)
        case failed(String)
    }

    let hostID: PersistentIdentifier
    private(set) var hostName: String
    private(set) var phase: Phase = .idle
    private(set) var tabs: [ShellTab] = []
    var selectedTabID: UUID?
    private(set) var keyExchange: String?
    private(set) var serverBanner: String?
    private(set) var hostKeyFingerprint: String?
    var hostKeyPrompt: HostKeyPrompt?
    var hostKeyChange: HostKeyChange?

    @ObservationIgnored private var connection: SSHConnection?
    /// Bumped on every connect or disconnect, so stale callbacks do nothing.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let context: ModelContext

    init(host: HostRecord, context: ModelContext) {
        hostID = host.persistentModelID
        hostName = host.name
        self.context = context
    }

    var isBusy: Bool {
        if case .connecting = phase { return true }
        return false
    }

    var isLive: Bool { phase == .connected || isBusy }

    var selectedTab: ShellTab? {
        tabs.first { $0.id == selectedTabID } ?? tabs.first
    }

    // MARK: Connecting

    func connect() async {
        guard !isLive else { return }
        generation += 1
        let attempt = generation
        hostKeyChange = nil

        guard let host = context.model(for: hostID) as? HostRecord else {
            phase = .failed("This host no longer exists.")
            return
        }
        hostName = host.name
        do {
            guard host.proxyJump.isEmpty else { throw SSHClientError.proxyJumpUnsupported }
            guard !host.user.isEmpty else {
                throw SSHClientError.connectFailed("Add a user name for \(host.name) in the host settings.")
            }
            guard let identity = host.identity ?? defaultIdentity() else {
                throw SSHClientError.connectFailed("No key to sign in with. Create or import a key in Keys, or pick one for this host.")
            }
            let snapshot = identity.loaderSnapshot
            let (hostname, port, user, name, address) = (host.hostname, host.port, host.user, host.name, host.address)
            let trustIdentity = HostKeyTrust.identity(host: hostname, port: port)

            phase = .connecting("Unlocking \u{201C}\(snapshot.name)\u{201D}…")
            let key = try await Task.detached(priority: .userInitiated) {
                try SSHIdentityLoader.privateKey(for: snapshot, host: name)
            }.value
            guard attempt == generation else { return }

            phase = .connecting("Connecting to \(hostname)…")
            let connection = try await SSHConnection.connect(
                host: hostname,
                port: port,
                username: user,
                privateKey: key
            ) { [weak self] hostKey in
                guard let self else { throw HostKeyError.rejected }
                try await self.verify(PresentedHostKey(hostKey), identity: trustIdentity, address: address)
            }
            guard attempt == generation else {
                connection.close()
                return
            }
            self.connection = connection
            keyExchange = connection.info.keyExchange
            serverBanner = connection.info.serverBanner
            hostKeyFingerprint = PresentedHostKey(connection.info.hostKey).fingerprint
            connection.closed.whenComplete { [weak self] result in
                let error = (try? result.get()) ?? nil
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.connectionClosed(error: error, attempt: attempt) }
                }
            }

            phase = .connecting("Starting shell…")
            if tabs.isEmpty { tabs = [makeTab()] }
            for tab in tabs { try await openShell(in: tab, over: connection) }
            if selectedTabID == nil { selectedTabID = tabs.first?.id }
            phase = .connected
        } catch {
            guard attempt == generation else { return }
            connection?.close()
            connection = nil
            hostKeyPrompt = nil
            if case HostKeyError.mismatch(let stored, let presented, let keyType)? = error as? HostKeyError {
                hostKeyChange = HostKeyChange(
                    hostName: host.name,
                    address: host.address,
                    identity: HostKeyTrust.identity(host: host.hostname, port: host.port),
                    storedFingerprint: stored,
                    presented: PresentedHostKey(keyType: keyType, blob: Data(base64Encoded: presented) ?? Data())
                )
            }
            phase = .failed(error.localizedDescription)
        }
    }

    func disconnect() {
        generation += 1
        connection?.close()
        connection = nil
        for tab in tabs { tab.detach() }
        hostKeyPrompt?.continuation.resume(throwing: HostKeyError.rejected)
        hostKeyPrompt = nil
        phase = .idle
    }

    /// Called when the app returns to the foreground: iOS may have killed the socket meanwhile.
    func checkAlive() async {
        guard phase == .connected, let connection else { return }
        guard connection.isActive, let shell = tabs.compactMap(\.shell).first else {
            connection.close()
            return
        }
        if await !shell.ping() { connection.close() }
    }

    // MARK: Tabs

    func newTab() {
        let tab = makeTab()
        tabs.append(tab)
        selectedTabID = tab.id
        guard phase == .connected, let connection else { return }
        Task {
            do {
                try await openShell(in: tab, over: connection)
            } catch {
                tab.note("couldn't open a shell: \(error.localizedDescription)")
            }
        }
    }

    func close(_ tab: ShellTab) {
        tab.shell?.close()
        tabs.removeAll { $0.id == tab.id }
        if selectedTabID == tab.id { selectedTabID = tabs.last?.id }
        if tabs.isEmpty { endSession(reason: "All tabs closed.") }
    }

    private func makeTab() -> ShellTab {
        let tab = ShellTab(title: hostName)
        tab.session = self
        return tab
    }

    private func openShell(in tab: ShellTab, over connection: SSHConnection) async throws {
        let shell = try await connection.openShell(
            columns: tab.columns,
            rows: tab.rows,
            onData: { [weak tab] bytes in
                // DispatchQueue.main keeps chunks in order; unstructured Tasks don't promise that.
                DispatchQueue.main.async { MainActor.assumeIsolated { tab?.receive(bytes) } }
            },
            onClose: { [weak self, weak tab] status in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let tab else { return }
                        self.shellExited(tab, status: status)
                    }
                }
            }
        )
        tab.attach(shell)
    }

    private func shellExited(_ tab: ShellTab, status: Int?) {
        guard tab.isRunning else { return }
        tab.detach()
        guard phase == .connected else { return }
        tab.note(status.map { "process exited with status \($0)" } ?? "shell closed")
        if !tabs.contains(where: \.isRunning) {
            endSession(reason: status.map { "The shell exited with status \($0)." } ?? "The shell closed.")
        }
    }

    private func endSession(reason: String) {
        generation += 1
        connection?.close()
        connection = nil
        for tab in tabs { tab.detach() }
        phase = tabs.isEmpty ? .idle : .disconnected(reason)
    }

    private func connectionClosed(error: Error?, attempt: Int) {
        guard attempt == generation, phase == .connected else { return }
        connection = nil
        let reason = error.map { SSHConnection.describe($0).localizedDescription } ?? "The connection was lost."
        for tab in tabs where tab.isRunning {
            tab.detach()
            tab.note("disconnected")
        }
        phase = .disconnected(reason)
    }

    // MARK: Host keys

    private func verify(_ key: PresentedHostKey, identity: String, address: String) async throws {
        let stored = knownKeys(for: identity).map(\.presentedKey)
        switch HostKeyTrust.evaluate(presented: key, stored: stored) {
        case .trusted:
            return
        case .changed(let storedFingerprint):
            throw HostKeyError.mismatch(stored: storedFingerprint, presented: key.blob.base64EncodedString(), keyType: key.keyType)
        case .unknown:
            phase = .connecting("Waiting for you to check the host key…")
            try await withCheckedThrowingContinuation { continuation in
                hostKeyPrompt = HostKeyPrompt(hostName: hostName, address: address, key: key, continuation: continuation)
            }
            context.insert(KnownHostRecord(identity: identity, key: key))
            try? context.save()
            phase = .connecting("Signing in…")
        }
    }

    func answerHostKeyPrompt(trust: Bool) {
        guard let prompt = hostKeyPrompt else { return }
        hostKeyPrompt = nil
        if trust {
            prompt.continuation.resume()
        } else {
            prompt.continuation.resume(throwing: HostKeyError.rejected)
        }
    }

    /// After the user confirms a legitimate key change: forget the old key, trust the new one, reconnect.
    func replaceHostKey(_ change: HostKeyChange) async {
        for record in knownKeys(for: change.identity) where record.keyType == change.presented.keyType {
            context.delete(record)
        }
        context.insert(KnownHostRecord(identity: change.identity, key: change.presented))
        try? context.save()
        hostKeyChange = nil
        await connect()
    }

    private func knownKeys(for identity: String) -> [KnownHostRecord] {
        let descriptor = FetchDescriptor<KnownHostRecord>(predicate: #Predicate { $0.identity == identity })
        return (try? context.fetch(descriptor)) ?? []
    }

    private func defaultIdentity() -> IdentityRecord? {
        let identities = (try? context.fetch(FetchDescriptor<IdentityRecord>())) ?? []
        return identities.first { $0.isDefault && $0.isAllowed }
    }
}
