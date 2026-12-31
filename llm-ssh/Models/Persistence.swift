import CryptoKit
import Foundation
import SwiftData

/// Every SwiftData model the app stores.
enum AppSchema {
  static let models: [any PersistentModel.Type] = [
    HostRecord.self,
    HostGroupRecord.self,
    IdentityRecord.self,
    KnownHostRecord.self,
    TaskRecord.self,
    AgentSessionRecord.self,
  ]
}

enum OSFamily: String, CaseIterable, Codable, Identifiable {
  case ubuntu, debian, rocky, fedora, alpine, arch, macOS, freeBSD, other

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .ubuntu: "Ubuntu"
    case .debian: "Debian"
    case .rocky: "Rocky"
    case .fedora: "Fedora"
    case .alpine: "Alpine"
    case .arch: "Arch"
    case .macOS: "macOS"
    case .freeBSD: "FreeBSD"
    case .other: "Other"
    }
  }

  var badgePrefix: String {
    switch self {
    case .ubuntu: "U"
    case .debian: "D"
    case .rocky: "R"
    case .fedora: "F"
    case .alpine: "A"
    case .arch: "Ar"
    case .macOS: "M"
    case .freeBSD: "BSD"
    case .other: "SH"
    }
  }

  var tint: BadgeTint {
    switch self {
    case .ubuntu, .freeBSD: .amber
    case .rocky, .macOS: .green
    case .debian, .fedora, .alpine, .arch, .other: .blue
    }
  }
}

@Model
final class HostRecord {
  var name: String = ""
  var hostname: String = ""
  var user: String = ""
  var port: Int = 22
  /// Jump host in ssh_config ProxyJump syntax, empty for a direct connection.
  var proxyJump: String = ""
  var osFamilyRaw: String = OSFamily.other.rawValue
  var osVersion: String = ""
  var isProd: Bool = false
  /// IdentityFile from an imported ssh config, kept so the user knows which key the host expects.
  var identityFileHint: String = ""
  var createdAt: Date = Date.now
  var lastConnectedAt: Date?
  var group: HostGroupRecord?
  /// nil means "use the default identity".
  var identity: IdentityRecord?
  /// Whether new tabs run in tmux, if the server has it.
  var usesPersistentSessions: Bool = true
  /// Where tmux is, or empty to use the one that Tern finds.
  var tmuxPath: String = ""
  /// A `TmuxDetection` in JSON, or empty.
  var tmuxDetectionData: Data = Data()
  /// `KeptTabs` in JSON, or empty.
  var keptTabsData: Data = Data()
  /// `HostAgents` in JSON, or empty.
  var agentsData: Data = Data()
  @Relationship(deleteRule: .cascade, inverse: \AgentSessionRecord.host)
  var agentSessions: [AgentSessionRecord]? = []

  init(
    name: String = "",
    hostname: String = "",
    user: String = "",
    port: Int = 22,
    proxyJump: String = "",
    osFamily: OSFamily = .other,
    osVersion: String = "",
    isProd: Bool = false
  ) {
    self.name = name
    self.hostname = hostname
    self.user = user
    self.port = port
    self.proxyJump = proxyJump
    self.osFamilyRaw = osFamily.rawValue
    self.osVersion = osVersion
    self.isProd = isProd
  }

  var osFamily: OSFamily {
    get { OSFamily(rawValue: osFamilyRaw) ?? .other }
    set { osFamilyRaw = newValue.rawValue }
  }

  /// Short tile label, e.g. "U24" for Ubuntu 24.04.
  var badge: String {
    guard osFamily != .other else { return "SH" }
    let major = osVersion.prefix { $0.isNumber }.prefix(2)
    return osFamily.badgePrefix + major
  }

  var osLabel: String {
    switch (osFamily, osVersion.isEmpty) {
    case (.other, true): "Unknown OS"
    case (.other, false): osVersion
    case (_, true): osFamily.displayName
    case (_, false): "\(osFamily.displayName) \(osVersion)"
    }
  }

  var address: String { Self.address(user: user, hostname: hostname, port: port) }

  static func address(user: String, hostname: String, port: Int) -> String {
    let base = user.isEmpty ? hostname : "\(user)@\(hostname)"
    return port == 22 ? base : "\(base):\(port)"
  }

  var subtitle: String {
    proxyJump.isEmpty ? address : "\(address) via \(proxyJump)"
  }

  var effectiveIsProd: Bool { isProd || (group?.isProd ?? false) }

  var sessionHost: SessionHost {
    SessionHost(name: name, user: user.isEmpty ? "root" : user, os: osLabel)
  }
}

@Model
final class HostGroupRecord {
  var name: String = ""
  var isProd: Bool = false
  var createdAt: Date = Date.now
  @Relationship(deleteRule: .nullify, inverse: \HostRecord.group)
  var hosts: [HostRecord]? = []

  init(name: String = "", isProd: Bool = false) {
    self.name = name
    self.isProd = isProd
  }

  var hostList: [HostRecord] {
    (hosts ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}

/// Key types Tern stores.
///
/// 256-bit curves (P-256, Ed25519) are not allowed; see KeyPolicy.
nonisolated enum KeyKind: String, CaseIterable, Codable, Identifiable, Sendable {
  /// Post-quantum ML-DSA keys held in the Secure Enclave.
  case secureEnclaveMLDSA65
  case secureEnclaveMLDSA87
  case ecdsaP384
  case ecdsaP521
  case rsa

  var id: String { rawValue }

  var algorithm: String {
    switch self {
    case .secureEnclaveMLDSA65: MLDSALevel.mldsa65.algorithm
    case .secureEnclaveMLDSA87: MLDSALevel.mldsa87.algorithm
    case .ecdsaP384: "ecdsa-sha2-nistp384"
    case .ecdsaP521: "ecdsa-sha2-nistp521"
    case .rsa: "ssh-rsa"
    }
  }

  var isSecureEnclave: Bool { self == .secureEnclaveMLDSA65 || self == .secureEnclaveMLDSA87 }
}

/// What the New key screen can create.
nonisolated enum KeySpec: String, CaseIterable, Identifiable, Sendable {
  case secureEnclaveMLDSA65
  case secureEnclaveMLDSA87
  case ecdsaP384
  case ecdsaP521
  case rsa4096
  case rsa3072

  var id: String { rawValue }

  var kind: KeyKind {
    switch self {
    case .secureEnclaveMLDSA65: .secureEnclaveMLDSA65
    case .secureEnclaveMLDSA87: .secureEnclaveMLDSA87
    case .ecdsaP384: .ecdsaP384
    case .ecdsaP521: .ecdsaP521
    case .rsa4096, .rsa3072: .rsa
    }
  }

  var bits: Int {
    switch self {
    case .secureEnclaveMLDSA65: 0
    case .secureEnclaveMLDSA87: 0
    case .ecdsaP384: 384
    case .ecdsaP521: 521
    case .rsa4096: 4096
    case .rsa3072: 3072
    }
  }

  var displayName: String {
    switch self {
    case .secureEnclaveMLDSA65: "ML-DSA-65 · Secure Enclave"
    case .secureEnclaveMLDSA87: "ML-DSA-87 · Secure Enclave"
    case .ecdsaP384: "ECDSA P-384"
    case .ecdsaP521: "ECDSA P-521"
    case .rsa4096: "RSA 4096"
    case .rsa3072: "RSA 3072"
    }
  }

  var defaultName: String {
    switch self {
    case .secureEnclaveMLDSA65: "mldsa65 key"
    case .secureEnclaveMLDSA87: "mldsa87 key"
    case .ecdsaP384: "ecdsa-p384 key"
    case .ecdsaP521: "ecdsa-p521 key"
    case .rsa4096: "rsa-4096 key"
    case .rsa3072: "rsa-3072 key"
    }
  }

  var requiresSecureEnclave: Bool { kind.isSecureEnclave }

  /// Specs this device can create, best first.
  static var available: [KeySpec] {
    allCases.filter { !$0.requiresSecureEnclave || KeyStore.secureEnclaveAvailable }
  }

  var note: String {
    switch self {
    case .secureEnclaveMLDSA65, .secureEnclaveMLDSA87:
      """
      Post-quantum and hardware-backed: the private key is created inside the Secure Enclave and \
      can never leave this device. Servers must support the \(kind.algorithm) key type (IETF \
      draft); stock OpenSSH doesn't accept it yet, so keep a classical key for other servers.
      """
    case .ecdsaP384: "Small, fast, and accepted by any recent OpenSSH server."
    case .ecdsaP521:
      """
      Stronger curve, slightly larger signatures. Some older servers and network gear don't \
      support it.
      """
    case .rsa4096, .rsa3072:
      """
      Works with almost every server, including old ones. Slower and much larger keys. Creating \
      one can take a few seconds.
      """
    }
  }
}

@Model
final class IdentityRecord {
  var name: String = ""
  var kindRaw: String = KeyKind.ecdsaP384.rawValue
  /// Public key in OpenSSH wire format (the base64 part of an authorized_keys line).
  var publicKeyBlob: Data = Data()
  /// Keychain account that holds the private key, or the Secure Enclave key's wrapped blob.
  var keychainAccount: String = ""
  var requiresUserPresence: Bool = false
  var isDefault: Bool = false
  var wasImported: Bool = false
  /// Key size in bits (384, 521, or the RSA modulus size).
  var keyBits: Int = 0
  var createdAt: Date = Date.now
  @Relationship(deleteRule: .nullify, inverse: \HostRecord.identity)
  var hosts: [HostRecord]? = []

  init(
    name: String,
    kind: KeyKind,
    keyBits: Int,
    publicKeyBlob: Data,
    keychainAccount: String,
    requiresUserPresence: Bool,
    wasImported: Bool
  ) {
    self.name = name
    self.kindRaw = kind.rawValue
    self.keyBits = keyBits
    self.publicKeyBlob = publicKeyBlob
    self.keychainAccount = keychainAccount
    self.requiresUserPresence = requiresUserPresence
    self.wasImported = wasImported
  }

  /// nil for key types that are no longer allowed (e.g. keys made before the policy existed).
  var kind: KeyKind? { KeyKind(rawValue: kindRaw) }

  var algorithm: String { SSHKeyFormat.algorithm(of: publicKeyBlob) ?? "unknown" }

  /// Why this key breaks the key policy, or nil if it's allowed.
  var policyViolation: String? { KeyPolicy.violation(forPublicBlob: publicKeyBlob) }

  var isAllowed: Bool { policyViolation == nil }

  var storageName: String {
    kind?.isSecureEnclave == true
      ? "Secure Enclave (this device only)" : "Keychain (this device only)"
  }

  var typeName: String {
    switch kind {
    case .secureEnclaveMLDSA65: "ML-DSA-65 (post-quantum)"
    case .secureEnclaveMLDSA87: "ML-DSA-87 (post-quantum)"
    case .ecdsaP384: "ECDSA P-384"
    case .ecdsaP521: "ECDSA P-521"
    case .rsa: "RSA \(keyBits)"
    case nil: algorithm
    }
  }

  var publicKeyLine: String { SSHKeyFormat.publicKeyLine(publicKeyBlob, comment: name) }

  var fingerprint: String { SSHKeyFormat.fingerprint(publicKeyBlob) }

  var shortFingerprint: String { String(fingerprint.prefix(11)) + "…" }
}

/// A server host key the user has trusted (trust on first use), like a known_hosts line.
@Model
final class KnownHostRecord {
  /// "host" or "[host]:port", lowercased; see HostKeyTrust.identity.
  var identity: String = ""
  var keyType: String = ""
  var keyBlob: Data = Data()
  var addedAt: Date = Date.now

  init(identity: String, key: PresentedHostKey) {
    self.identity = identity
    self.keyType = key.keyType
    self.keyBlob = key.blob
  }

  var presentedKey: PresentedHostKey { PresentedHostKey(keyType: keyType, blob: keyBlob) }

  var fingerprint: String { presentedKey.fingerprint }
}

/// A message to a coding agent.
nonisolated struct AgentMessage: Codable, Equatable, Identifiable, Sendable {
  /// Tells whether the agent has it, so that it never gets it twice.
  var id = UUID()
  var text: String
}

/// A session with a coding agent on a host.
///
/// The conversation isn't in here: the agent has it, and tells it again.
@Model
final class AgentSessionRecord {
  var recordID: UUID = UUID()
  var host: HostRecord?
  /// Which `CodingAgent` it is.
  var agentID: String = ""
  var agentName: String = ""
  var command: String = ""
  var loginCommand: String?
  /// What Tern started the agent as, or empty if it's stopped.
  var holderID: String = ""
  /// Whether the agent goes on without a connection.
  var isKept: Bool = false
  /// The address of the server that the agent was started on.
  var address: String = ""
  /// The agent's own name for the session, or empty if it hasn't made it yet.
  var sessionID: String = ""
  /// Empty until the agent or the user has said something.
  var title: String = ""
  var folder: String = ""
  var phaseRaw: String = AgentState.Phase.starting.rawValue
  /// What it's about right now, in a line.
  var preview: String = ""
  /// `messages`, as JSON.
  private var messagesData: Data = Data()
  /// When something last happened.
  var updatedAt: Date = Date.now
  var createdAt: Date = Date.now

  init(agent: CodingAgent) {
    agentID = agent.id
    agentName = agent.name
    command = agent.command
    loginCommand = agent.loginCommand
  }

  /// Where the conversation stood when Tern last heard of it.
  var phase: AgentState.Phase {
    get { AgentState.Phase(rawValue: phaseRaw) ?? .idle }
    set { phaseRaw = newValue.rawValue }
  }

  /// What the user wrote and the agent may not have yet, the oldest first.
  var messages: [AgentMessage] {
    get { (try? JSONDecoder().decode([AgentMessage].self, from: messagesData)) ?? [] }
    set {
      guard let data = try? JSONEncoder().encode(newValue) else { return }
      messagesData = data
    }
  }

  var agent: CodingAgent {
    CodingAgent(id: agentID, name: agentName, command: command, loginCommand: loginCommand)
  }

  /// What to call the session in lists.
  var displayTitle: String { title.isEmpty ? "New session" : title }
}

// MARK: - Sample and preview data

enum SampleData {
  /// Adds a few demo groups and hosts.
  ///
  /// Offered from the empty Hosts screen.
  static func insert(into context: ModelContext) {
    let web = HostGroupRecord(name: "web")
    let k8s = HostGroupRecord(name: "k8s", isProd: true)
    let homelab = HostGroupRecord(name: "homelab")
    for group in [web, k8s, homelab] { context.insert(group) }

    func add(_ host: HostRecord, group: HostGroupRecord?, lastSeen: TimeInterval? = nil) {
      context.insert(host)
      host.group = group
      if let lastSeen { host.lastConnectedAt = Date.now.addingTimeInterval(-lastSeen) }
    }

    add(
      HostRecord(
        name: "web-01",
        hostname: "10.20.4.11",
        user: "agupta",
        osFamily: .rocky,
        osVersion: "9"
      ),
      group: web,
      lastSeen: 600
    )
    for index in 2...4 {
      add(
        HostRecord(
          name: "web-0\(index)",
          hostname: "10.20.4.1\(index)",
          user: "agupta",
          osFamily: .rocky,
          osVersion: "9"
        ),
        group: web
      )
    }
    add(
      HostRecord(
        name: "bastion",
        hostname: "bastion.example.com",
        user: "agupta",
        osFamily: .ubuntu,
        osVersion: "24.04"
      ),
      group: nil
    )
    add(
      HostRecord(
        name: "k8s-cp-01",
        hostname: "10.30.0.10",
        user: "agupta",
        proxyJump: "bastion",
        osFamily: .ubuntu,
        osVersion: "24.04"
      ),
      group: k8s,
      lastSeen: 3 * 3600
    )
    add(
      HostRecord(
        name: "homelab-nas",
        hostname: "nas.lan",
        user: "root",
        osFamily: .debian,
        osVersion: "12"
      ),
      group: homelab,
      lastSeen: 26 * 3600
    )
    try? context.save()
  }

  /// Adds coding agents and sessions with them to the demo hosts, for previews and UI tests.
  static func insertAgents(into context: ModelContext) {
    let hosts = (try? context.fetch(FetchDescriptor<HostRecord>())) ?? []
    guard let web = hosts.first(where: { $0.name == "web-01" }),
      let nas = hosts.first(where: { $0.name == "homelab-nas" })
    else { return }
    web.agents.programs = [
      FoundProgram(name: "opencode", path: "/home/agupta/.opencode/bin/opencode"),
      FoundProgram(name: "fx", path: "/usr/local/bin/fx"),
      FoundProgram(name: "claude", path: "/home/agupta/.local/bin/claude"),
    ]
    web.agents.add(name: "goose", command: "goose acp")
    nas.agents.programs = [FoundProgram(name: "opencode", path: "/usr/local/bin/opencode")]

    func add(
      _ title: String,
      agent index: Int = 0,
      on host: HostRecord,
      phase: AgentState.Phase,
      preview: String = "",
      minutesAgo: Double
    ) {
      let record = AgentSessionRecord(agent: host.agents.all[index])
      context.insert(record)
      record.host = host
      record.title = title
      record.phase = phase
      record.preview = preview
      record.folder = "/home/agupta/src/api"
      record.sessionID = title
      record.address = host.address
      if phase.isBusy {
        record.holderID = UUID().uuidString.lowercased()
        record.isKept = true
      }
      record.updatedAt = Date.now.addingTimeInterval(-60 * minutesAgo)
    }

    add(
      "Add a health check to the API",
      on: web,
      phase: .needsYou,
      preview: "Wants to run npm test",
      minutesAgo: 2
    )
    add(
      "Find out why backups are slow",
      on: nas,
      phase: .working,
      preview: "Reading the logs of the last run",
      minutesAgo: 12
    )
    add("Update the dependencies", agent: 1, on: web, phase: .idle, minutesAgo: 180)
    try? context.save()
  }
}

@MainActor
enum PreviewContainer {
  static let shared: ModelContainer = {
    let schema = Schema(AppSchema.models)
    let container: ModelContainer
    let key: SigningKey
    do {
      container = try ModelContainer(
        for: schema,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
      )
      key = try SigningKey.generate(.ecdsaP384, bits: 384)
    } catch {
      fatalError("Couldn't set up the preview data: \(error)")
    }
    SampleData.insert(into: container.mainContext)
    SampleData.insertAgents(into: container.mainContext)
    let identity = IdentityRecord(
      name: "preview p384",
      kind: .ecdsaP384,
      keyBits: 384,
      publicKeyBlob: key.publicBlob,
      keychainAccount: "preview",
      requiresUserPresence: true,
      wasImported: false
    )
    identity.isDefault = true
    container.mainContext.insert(identity)
    try? container.mainContext.save()
    return container
  }()

  /// The sample key, for previews that show one.
  static var identity: IdentityRecord {
    let identities = try? shared.mainContext.fetch(FetchDescriptor<IdentityRecord>())
    guard let identity = identities?.first else { fatalError("The preview data has no key") }
    return identity
  }
}
