import CryptoKit
import Foundation
import NIOCore
import NIOSSH
import SwiftData
import Testing
@testable import llm_ssh

/// The throwaway SSH server that scripts/test.sh starts (Docker locally, the Mac's own sshd in CI).
/// Without it these tests skip.
nonisolated enum TestServer {
    static let host = "127.0.0.1"
    private static let environment = ProcessInfo.processInfo.environment
    static var user: String { environment["TERN_TEST_SSH_USER"] ?? "tern" }
    /// The OS the server runs, as Tern names it ("Alpine" for the container, "macOS" in CI).
    static var osName: String { environment["TERN_TEST_SSH_OS"] ?? "Alpine" }

    static var port: Int? { environment["TERN_TEST_SSH_PORT"].flatMap(Int.init) }

    static var keyText: String? {
        environment["TERN_TEST_SSH_KEY"]
            .flatMap { Data(base64Encoded: $0) }
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    static var isAvailable: Bool { port != nil && keyText != nil }

    struct Missing: Error {}

    static func parsedKey() throws -> ParsedPrivateKey {
        guard let keyText else { throw Missing() }
        return try SSHKeyFormat.parsePrivateKey(keyText)
    }

    static func signingKey() throws -> NIOSSHPrivateKey {
        guard case .ecdsaP384(let key) = try parsedKey().key else { throw Missing() }
        return NIOSSHPrivateKey(p384Key: key)
    }

    static func connect(
        user: String = TestServer.user,
        port: Int? = nil,
        key: NIOSSHPrivateKey? = nil,
        validateHostKey: @escaping @Sendable (NIOSSHPublicKey) async throws -> Void = { _ in }
    ) async throws -> SSHConnection {
        guard let serverPort = port ?? self.port else { throw Missing() }
        return try await SSHConnection.connect(
            host: host, port: serverPort, username: user,
            privateKey: try key ?? signingKey(),
            validateHostKey: validateHostKey
        )
    }
}

/// Collects values handed to a @Sendable closure.
nonisolated private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.withLock { stored.append(value) } }
    var values: [Value] { lock.withLock { stored } }
}

@Suite("SSH against the test server", .serialized,
       .enabled(if: TestServer.isAvailable, "Run scripts/test.sh to start the test SSH server"))
struct SSHIntegrationTests {
    @Test func runsCommandsAndReportsExitStatus() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        #expect(KexPolicy.allowed.contains(connection.info.keyExchange))
        #expect(connection.info.serverBanner.hasPrefix("SSH-2.0-"))

        let result = try await connection.exec("echo hello; exit 3")
        #expect(result.output.contains("hello"))
        #expect(result.exitStatus == 3, "exit status \(String(describing: result.exitStatus)), output \(result.output.debugDescription)")
        #expect(!result.timedOut)
        for code in [0, 1, 42] {
            let again = try await connection.exec("exit \(code)")
            #expect(again.exitStatus == code, "exit \(code) gave \(String(describing: again.exitStatus))")
        }
    }

    /// A command can close its output well before it exits; the status still comes at the end.
    @Test func keepsTheExitStatusAfterOutputCloses() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let results = try await withThrowingTaskGroup(of: SSHExecResult.self) { group in
            for _ in 0..<6 {
                group.addTask { try await connection.exec("echo early; exec >&- 2>&-; sleep 0.3; exit 5") }
            }
            return try await group.reduce(into: [SSHExecResult]()) { $0.append($1) }
        }
        for result in results {
            #expect(result.output.contains("early"), "output \(result.output.debugDescription)")
            #expect(result.exitStatus == 5, "status \(String(describing: result.exitStatus)), timed out \(result.timedOut), output \(result.output.debugDescription)")
        }
    }

    @Test func detectsTheServersOS() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let result = try await connection.exec(OSDetector.command)
        let detected = try #require(OSDetector.parse(result.output))
        #expect(detected.family.displayName == TestServer.osName)
        #expect(!detected.version.isEmpty)
    }

    @Test func runsCommandsInParallelOnOneConnection() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let outputs = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for index in 0..<5 {
                group.addTask { (index, try await connection.exec("sleep 0.3; echo \(index)").output) }
            }
            return try await group.reduce(into: [Int: String]()) { $0[$1.0] = $1.1 }
        }
        for index in 0..<5 {
            #expect(outputs[index]?.trimmingCharacters(in: .whitespacesAndNewlines) == "\(index)")
        }
    }

    @Test func stopsACommandAtItsTimeLimit() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let start = ContinuousClock.now
        let result = try await connection.exec("sleep 30", timeout: .seconds(1))
        #expect(result.timedOut)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func showsTheHostKeyAndHonoursARejection() async throws {
        let seen = Box<PresentedHostKey>()
        let connection = try await TestServer.connect { seen.append(PresentedHostKey($0)) }
        connection.close()
        let key = try #require(seen.values.first)
        #expect(key.fingerprint.hasPrefix("SHA256:"))
        #expect(!key.blob.isEmpty)

        await #expect(throws: (any Error).self) {
            _ = try await TestServer.connect { _ in throw HostKeyError.rejected }
        }
    }

    @Test func refusesAnUnknownKeyOrUser() async throws {
        await #expect(throws: (any Error).self) {
            _ = try await TestServer.connect(key: NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey()))
        }
        await #expect(throws: (any Error).self) {
            _ = try await TestServer.connect(user: "nobody")
        }
    }

    @Test func explainsAClosedPort() async throws {
        do {
            _ = try await TestServer.connect(port: 1)
            Issue.record("Connected to a closed port")
        } catch {
            #expect(SSHConnection.describe(error).localizedDescription.localizedCaseInsensitiveContains("refused"))
        }
    }

    @Test func noticesAClosedConnection() async throws {
        let connection = try await TestServer.connect()
        #expect(connection.isActive)
        connection.close()
        _ = try? await connection.closed.get()
        #expect(!connection.isActive)
        await #expect(throws: (any Error).self) { _ = try await connection.exec("true") }
    }
}

/// The host editor's Test connection button, end to end.
@Suite("Host tester", .serialized)
struct HostTesterTests {
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(for: Schema(AppSchema.models),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return ModelContext(container)
    }

    private func settings(port: Int = TestServer.port ?? 22, user: String = TestServer.user) -> HostTester.Settings {
        HostTester.Settings(name: "box", hostname: TestServer.host, port: port, user: user, proxyJump: "", identity: nil)
    }

    /// Runs one test with a new tester, trusting any host key prompt, and returns how it ended.
    private func run(_ settings: HostTester.Settings, in context: ModelContext,
                     prompts: inout Int) async throws -> (HostTester.State, OSDetector.Result?) {
        let tester = HostTester()
        var detected: OSDetector.Result?
        tester.test(settings, context: context) { detected = $0 }
        for _ in 0..<300 {
            try await Task.sleep(for: .milliseconds(50))
            if tester.hostKeyPrompt != nil {
                prompts += 1
                tester.answerHostKeyPrompt(trust: true)
            }
            switch tester.state {
            case .idle, .testing: continue
            case .succeeded, .failed: return (tester.state, detected)
            }
        }
        Issue.record("The test didn't finish: \(tester.state)")
        return (tester.state, detected)
    }

    @Test func needsAKey() async throws {
        let context = try makeContext()
        var prompts = 0
        let (state, _) = try await run(settings(), in: context, prompts: &prompts)
        guard case .failed(let message) = state else { Issue.record("Expected a failure, got \(state)"); return }
        #expect(message.hasPrefix("No key to sign in with"))
    }

    @Test func needsAUser() async throws {
        let context = try makeContext()
        var prompts = 0
        let (state, _) = try await run(settings(user: ""), in: context, prompts: &prompts)
        #expect(state == .failed("Add a user name first."))
    }

    @Test(arguments: [0, 65536, 222222])
    func needsAValidPort(port: Int) async throws {
        let context = try makeContext()
        var prompts = 0
        let (state, _) = try await run(settings(port: port), in: context, prompts: &prompts)
        #expect(state == .failed("Port must be between 1 and 65535."))
    }

    @Test(.enabled(if: TestServer.isAvailable, "Run scripts/test.sh to start the test SSH server"))
    func trustsTheServerThenRemembersIt() async throws {
        let context = try makeContext()
        let stored = try KeyStore.importKey(try TestServer.parsedKey(), requireUserPresence: false)
        defer { KeyStore.deleteKey(account: stored.account) }
        let identity = IdentityRecord(name: "integration", kind: stored.kind, keyBits: stored.bits,
                                      publicKeyBlob: stored.publicBlob, keychainAccount: stored.account,
                                      requiresUserPresence: false, wasImported: true)
        identity.isDefault = true
        context.insert(identity)

        // First time: asks about the host key, saves it, and reads the OS.
        var prompts = 0
        let (first, detected) = try await run(settings(), in: context, prompts: &prompts)
        guard case .succeeded(let message) = first else { Issue.record("Expected success, got \(first)"); return }
        #expect(message.contains("Found \(TestServer.osName)"))
        #expect(detected?.family.displayName == TestServer.osName)
        #expect(prompts == 1)
        #expect(try context.fetchCount(FetchDescriptor<KnownHostRecord>()) == 1)

        // Second time: the saved key is trusted, so no prompt.
        let (second, _) = try await run(settings(), in: context, prompts: &prompts)
        guard case .succeeded = second else { Issue.record("Expected success, got \(second)"); return }
        #expect(prompts == 1)

        // A different key for the same server fails instead of asking.
        let known = try #require(try context.fetch(FetchDescriptor<KnownHostRecord>()).first)
        known.keyBlob = Data([1, 2, 3])
        let (third, _) = try await run(settings(), in: context, prompts: &prompts)
        guard case .failed(let mismatch) = third else { Issue.record("Expected a failure, got \(third)"); return }
        #expect(mismatch.contains("doesn't match"))
        #expect(prompts == 1)
    }
}
