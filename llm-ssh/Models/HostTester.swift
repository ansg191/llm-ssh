import Foundation
import Observation
import SwiftData

/// Tries a host's settings from the editor before they're saved: connects once, checks the host
/// key like a real session would, and reads the OS and version.
@Observable
final class HostTester {
    enum State: Equatable {
        case idle
        case testing(String)
        case succeeded(String)
        case failed(String)
    }

    struct Settings {
        var name: String
        var hostname: String
        var port: Int
        var user: String
        var proxyJump: String
        var identity: IdentityRecord?
    }

    private(set) var state: State = .idle
    var hostKeyPrompt: HostKeyPrompt?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var context: ModelContext?

    var isTesting: Bool {
        if case .testing = state { return true }
        return false
    }

    /// Runs the test; onDetected gets the OS when it could be read.
    func test(_ settings: Settings, context: ModelContext, onDetected: @escaping (OSDetector.Result) -> Void) {
        task?.cancel()
        self.context = context
        task = Task {
            await run(settings, context: context, onDetected: onDetected)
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

    private func run(_ settings: Settings, context: ModelContext, onDetected: @escaping (OSDetector.Result) -> Void) async {
        let hostname = settings.hostname
        let name = settings.name.isEmpty ? hostname : settings.name
        let address = settings.port == 22 ? hostname : "\(hostname):\(settings.port)"
        var connection: SSHConnection?
        do {
            guard settings.proxyJump.isEmpty else { throw SSHClientError.proxyJumpUnsupported }
            guard !settings.user.isEmpty else { throw SSHClientError.connectFailed("Add a user name first.") }
            guard (1...65535).contains(settings.port) else { throw SSHClientError.connectFailed("Port must be between 1 and 65535.") }
            let identities = (try? context.fetch(FetchDescriptor<IdentityRecord>())) ?? []
            guard let identity = settings.identity ?? identities.first(where: { $0.isDefault && $0.isAllowed }) else {
                throw SSHClientError.connectFailed("No key to sign in with. Create or import a key in Keys, or pick one for this host.")
            }
            let snapshot = identity.loaderSnapshot
            state = .testing("Unlocking \u{201C}\(snapshot.name)\u{201D}…")
            let key = try await Task.detached(priority: .userInitiated) {
                try SSHIdentityLoader.signingKey(for: snapshot, host: name)
            }.value
            try Task.checkCancellation()

            state = .testing("Connecting to \(hostname)…")
            let trustIdentity = HostKeyTrust.identity(host: hostname, port: settings.port)
            connection = try await SSHConnection.connect(
                host: hostname,
                port: settings.port,
                username: settings.user,
                privateKey: key
            ) { [weak self] hostKey in
                guard let self else { throw HostKeyError.rejected }
                try await self.verify(hostKey, identity: trustIdentity, name: name, address: address)
            }
            try Task.checkCancellation()

            state = .testing("Reading the OS…")
            let result = try? await connection?.exec(OSDetector.command, timeout: .seconds(15))
            connection?.close()
            if let output = result?.output, let detected = OSDetector.parse(output) {
                onDetected(detected)
                let label = detected.family == .other ? detected.version : "\(detected.family.displayName) \(detected.version)"
                state = .succeeded("Connected as \(settings.user). Found \(label.trimmingCharacters(in: .whitespaces)).")
            } else {
                state = .succeeded("Connected as \(settings.user). Couldn't tell which OS it runs.")
            }
        } catch {
            connection?.close()
            // The server may have hung up while the prompt was open.
            answerHostKeyPrompt(trust: false)
            guard !Task.isCancelled else { return }
            if case HostKeyError.mismatch? = error as? HostKeyError {
                state = .failed("The server's key doesn't match the one Tern saved for \(address). Connect from the host screen to review it.")
            } else if case HostKeyError.rejected? = error as? HostKeyError {
                state = .failed("You didn't trust the server's key, so Tern didn't sign in.")
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// The same trust rules as a session: known keys pass, a changed key fails, a new key asks.
    private func verify(_ key: PresentedHostKey, identity: String, name: String, address: String) async throws {
        let descriptor = FetchDescriptor<KnownHostRecord>(predicate: #Predicate { $0.identity == identity })
        let stored = ((try? context?.fetch(descriptor)) ?? []).map(\.presentedKey)
        switch HostKeyTrust.evaluate(presented: key, stored: stored) {
        case .trusted:
            return
        case .changed(let storedFingerprint):
            throw HostKeyError.mismatch(stored: storedFingerprint, presented: key.blob.base64EncodedString(), keyType: key.keyType)
        case .unknown:
            state = .testing("Waiting for you to check the host key…")
            try await withCheckedThrowingContinuation { continuation in
                hostKeyPrompt = HostKeyPrompt(hostName: name, address: address, key: key, continuation: continuation)
            }
            context?.insert(KnownHostRecord(identity: identity, key: key))
            try? context?.save()
            state = .testing("Signing in…")
        }
    }
}
