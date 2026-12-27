import CryptoKit
import Foundation
import Network
import SwiftData
import Synchronization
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

    /// A P-521 and an RSA key that the server also accepts.
    static var otherKeyTexts: [String] {
        (environment["TERN_TEST_SSH_OTHER_KEYS"] ?? "").split(separator: ",")
            .compactMap { Data(base64Encoded: String($0)) }
            .compactMap { String(data: $0, encoding: .utf8) }
    }

    static var isAvailable: Bool { port != nil && keyText != nil }

    struct Missing: Error {}

    static func parsedKey() throws -> ParsedPrivateKey {
        guard let keyText else { throw Missing() }
        return try SSHKeyFormat.parsePrivateKey(keyText)
    }

    static func connect(
        user: String = TestServer.user,
        port: Int? = nil,
        key: SigningKey? = nil,
        validateHostKey: @escaping @Sendable (PresentedHostKey) async throws -> Void = { _ in }
    ) async throws -> SSHConnection {
        guard let serverPort = port ?? self.port else { throw Missing() }
        return try await SSHConnection.connect(
            host: host, port: serverPort, username: user,
            privateKey: try key ?? parsedKey().key,
            validateHostKey: validateHostKey
        )
    }
}

/// Collects values handed to a @Sendable closure.
nonisolated private final class Box<Value: Sendable>: Sendable {
    private let stored = Mutex<[Value]>([])
    func append(_ value: Value) { stored.withLock { $0.append(value) } }
    var values: [Value] { stored.withLock { $0 } }
}

@Suite("SSH against the test server", .serialized,
       .enabled(if: TestServer.isAvailable, "Run scripts/test.sh to start the test SSH server"))
struct SSHIntegrationTests {
    @Test func runsCommandsAndReportsExitStatus() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        // Both test servers run an OpenSSH that has the hybrids.
        #expect(connection.info.keyExchange.isPostQuantum, "\(connection.info.keyExchange)")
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
        let connection = try await TestServer.connect { seen.append($0) }
        connection.close()
        let key = try #require(seen.values.first)
        #expect(key.fingerprint.hasPrefix("SHA256:"))
        #expect(!key.blob.isEmpty)

        await #expect(throws: HostKeyError.rejected) {
            _ = try await TestServer.connect { _ in throw HostKeyError.rejected }
        }
    }

    @Test func refusesAnUnknownKeyOrUser() async throws {
        await #expect(throws: SSHClientError.authenticationFailed) {
            _ = try await TestServer.connect(key: SigningKey.generate(.ecdsaP384, bits: 384))
        }
        await #expect(throws: SSHClientError.authenticationFailed) {
            _ = try await TestServer.connect(user: "nobody")
        }
    }

    /// The usual advice, to check authorized_keys, would send people the wrong way.
    @Test func explainsARejectedMLDSAKey() async throws {
        let mldsa = try MLDSA65.PrivateKey()
        let blob = SSHKeyFormat.mldsaPublicBlob(level: .mldsa65, raw: mldsa.publicKey.rawRepresentation)
        let key = try SigningKey.external(publicBlob: blob) { try mldsa.signature(for: $0) }
        await #expect(throws: SSHClientError.mldsaKeyRejected) {
            _ = try await TestServer.connect(key: key)
        }
    }

    @Test func explainsAClosedPort() async throws {
        do {
            _ = try await TestServer.connect(port: 1)
            Issue.record("Connected to a closed port")
        } catch {
            #expect(error.localizedDescription.localizedCaseInsensitiveContains("refused"))
        }
    }

    @Test func noticesAClosedConnection() async throws {
        let connection = try await TestServer.connect()
        #expect(connection.isActive)
        connection.close()
        #expect(await connection.waitUntilClosed() == nil)
        #expect(!connection.isActive)
        #expect(await !connection.ping())
        await #expect(throws: SSHClientError.connectionClosed) { _ = try await connection.exec("true") }
    }

    /// Rust holds on to Swift's objects while it needs them, and has to let go of every one.
    @Test func givesSwiftsObjectsBack() async throws {
        final class Witness: Sendable {}
        weak var heldByTheHostKeyCheck: Witness?
        weak var transport: NetworkTransport?
        do {
            let witness = Witness()
            heldByTheHostKeyCheck = witness
            let connection = try await TestServer.connect { _ in withExtendedLifetime(witness) {} }
            transport = Mirror(reflecting: connection).descendant("transport") as? NetworkTransport
            #expect(transport != nil)
            #expect(try await connection.exec("true").exitStatus == 0)
        }
        // Freeing the connection says goodbye first, which takes a moment.
        for _ in 0..<100 where heldByTheHostKeyCheck != nil || transport != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(heldByTheHostKeyCheck == nil)
        #expect(transport == nil)
    }

    /// Several checks can overlap: the app comes back to the foreground just as the network does.
    @Test func answersPings() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let answers = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<5 { group.addTask { await connection.ping() } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(answers == [Bool](repeating: true, count: 5))
        #expect(connection.isActive)
    }

    @Test func saysWhyAConnectionWasGivenUp() async throws {
        let connection = try await TestServer.connect()
        let reason = connection.abandon()
        #expect(reason as? NetworkTransport.Failure == .unresponsive)
        #expect(await connection.waitUntilClosed() as? NetworkTransport.Failure == .unresponsive)
    }

    @Test func runsAShell() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let shell = try await connection.openShell(columns: 91, rows: 33)
        shell.write(Data("stty size; exit 7\n".utf8))
        var output: [UInt8] = []
        var status: Int?
        reading: while let event = await shell.read() {
            switch event {
            case .output(let bytes): output += bytes
            case .closed(let exitStatus, let connectionLost):
                status = exitStatus
                #expect(!connectionLost)
                break reading
            }
        }
        #expect(String(decoding: output, as: UTF8.self).contains("33 91"))
        #expect(status == 7)
        #expect(connection.isActive)
    }

    @Test func keepsTheStartAndTheEndOfLongOutput() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let result = try await connection.exec("echo first; head -c 3000000 /dev/zero | tr '\\0' x; echo; echo last", maxBytes: 4096)
        #expect(result.output.hasPrefix("first\n"))
        #expect(result.output.hasSuffix("x\nlast\n"))
        #expect(result.truncated)
        #expect(result.exitStatus == 0)
        #expect(result.output.contains("[\(3_000_012 - 4096) bytes of output not kept]"))
    }

    @Test func returnsPartialOutputWhenCancelled() async throws {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        let command = Task { try await connection.exec("echo started; sleep 30") }
        try await Task.sleep(for: .milliseconds(700))
        command.cancel()
        let result = try await command.value
        #expect(result.output == "started\n")
        #expect(!result.timedOut)
        #expect(connection.isActive)
    }

    /// ssh-keygen made these, and the server knows them all.
    @Test func signsInWithEveryKindOfSoftwareKey() async throws {
        let keys = try TestServer.otherKeyTexts.map(SSHKeyFormat.parsePrivateKey)
        #expect(keys.map(\.algorithmName) == ["ECDSA P-521", "RSA 3072"])
        for parsed in keys {
            // As if it came back from the Keychain.
            let key = try SigningKey.load(parsed.key.kind, secret: parsed.key.secret)
            let connection = try await TestServer.connect(key: key)
            #expect(try await connection.exec("echo in").output == "in\n", "\(parsed.algorithmName)")
            connection.close()
        }
    }
}

/// How connecting fails, without a server that speaks SSH.
@Suite("Connecting")
struct ConnectingTests {
    private func connect(to server: FakeServer) async throws {
        _ = try await SSHConnection.connect(
            host: "127.0.0.1", port: Int(server.port), username: "me",
            privateKey: SigningKey.generate(.ecdsaP384, bits: 384)
        ) { _ in }
    }

    @Test func explainsWhatIsntSSH() async throws {
        let web = try await FakeServer(says: "HTTP/1.1 400 Bad Request\r\n\r\n", thenCloses: true)
        await #expect(throws: SSHClientError.malformedServerHello) { try await connect(to: web) }
        let old = try await FakeServer(says: "SSH-1.5-old\r\n")
        await #expect(throws: SSHClientError.unsupportedProtocol("SSH-1.5-old")) { try await connect(to: old) }
        // OpenSSH after too many failed sign-ins from one address.
        let busy = try await FakeServer(says: "Not allowed at this time\r\n", thenCloses: true)
        await #expect(throws: SSHClientError.connectFailed("The server closed the connection: Not allowed at this time")) {
            try await connect(to: busy)
        }
    }

    @Test func explainsAnUnknownName() async throws {
        do {
            _ = try await SSHConnection.connect(host: "tern-test.invalid", port: 22, username: "me",
                                                privateKey: SigningKey.generate(.ecdsaP384, bits: 384)) { _ in }
            Issue.record("Connected to a host that doesn't exist")
        } catch {
            #expect(error.localizedDescription == "The host name couldn't be found.")
        }
    }

    /// The user taps Cancel while a server says nothing.
    @Test(.timeLimit(.minutes(1))) func stopsWhenCancelled() async throws {
        let silent = try await FakeServer(says: "")
        let attempt = Task { try await connect(to: silent) }
        // Any earlier, and the server might never hear of this client.
        await silent.waitUntilClientSpeaks()
        let start = ContinuousClock.now
        attempt.cancel()
        await #expect(throws: (any Error).self) { try await attempt.value }
        #expect(ContinuousClock.now - start < .seconds(2))
        // The socket closes as well, not just the wait.
        await silent.waitUntilClientLeaves()
    }
}

/// Accepts one connection on this Mac, says one thing, and waits.
nonisolated private final class FakeServer: Sendable {
    private let listener: NWListener
    private let (spoke, speaking) = AsyncStream.makeStream(of: Void.self)
    private let (left, leaving) = AsyncStream.makeStream(of: Void.self)
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(says greeting: String, thenCloses closes: Bool = false) async throws {
        // Only on 127.0.0.1. A listener on every address can get a port that another program already has on
        // 127.0.0.1, and then the client reaches that program.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "fake server")
        listener.newConnectionHandler = { [speaking, leaving] connection in
            connection.start(queue: queue)
            if !greeting.isEmpty {
                connection.send(content: Data(greeting.utf8), contentContext: closes ? .finalMessage : .defaultMessage,
                                isComplete: closes, completion: .contentProcessed { _ in })
            }
            @Sendable func drain() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if data != nil { speaking.finish() }
                    if isComplete || error != nil {
                        leaving.finish()
                        connection.cancel()
                    } else {
                        drain()
                    }
                }
            }
            drain()
        }
        let (ready, becomingReady) = AsyncStream.makeStream(of: Void.self)
        listener.stateUpdateHandler = { if case .ready = $0 { becomingReady.finish() } }
        listener.start(queue: queue)
        for await _ in ready {}
    }

    deinit { listener.cancel() }

    func waitUntilClientSpeaks() async { for await _ in spoke {} }
    func waitUntilClientLeaves() async { for await _ in left {} }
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

    /// Imports the key that the server accepts. Returns its Keychain account.
    private func addKey(to context: ModelContext) throws -> String {
        let stored = try KeyStore.importKey(try TestServer.parsedKey(), requireUserPresence: false)
        let identity = IdentityRecord(name: "integration", kind: stored.kind, keyBits: stored.bits,
                                      publicKeyBlob: stored.publicBlob, keychainAccount: stored.account,
                                      requiresUserPresence: false, wasImported: true)
        identity.isDefault = true
        context.insert(identity)
        return stored.account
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
        let account = try addKey(to: context)
        defer { KeyStore.deleteKey(account: account) }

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

    /// Testing again while the first test still asks about the host key. Only the second one counts.
    @Test(.enabled(if: TestServer.isAvailable, "Run scripts/test.sh to start the test SSH server"))
    func aNewTestReplacesTheOneBefore() async throws {
        let context = try makeContext()
        let account = try addKey(to: context)
        defer { KeyStore.deleteKey(account: account) }
        let tester = HostTester()
        var detections = 0
        func prompt(after old: HostKeyPrompt?) async throws -> HostKeyPrompt? {
            for _ in 0..<200 {
                if let prompt = tester.hostKeyPrompt, prompt.id != old?.id { return prompt }
                try await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }

        tester.test(settings(), context: context) { _ in detections += 1 }
        let first = try #require(try await prompt(after: nil))
        tester.test(settings(), context: context) { _ in detections += 1 }
        #expect(tester.hostKeyPrompt == nil, "the old question went with its test")
        let second = try #require(try await prompt(after: first))
        // Whatever the first test still had to do, it leaves this question alone.
        try await Task.sleep(for: .milliseconds(300))
        #expect(tester.hostKeyPrompt?.id == second.id)

        tester.answerHostKeyPrompt(trust: true)
        for _ in 0..<200 where tester.isTesting { try await Task.sleep(for: .milliseconds(20)) }
        guard case .succeeded = tester.state else { Issue.record("Expected success, got \(tester.state)"); return }
        #expect(detections == 1)
        #expect(try context.fetchCount(FetchDescriptor<KnownHostRecord>()) == 1)
    }
}
