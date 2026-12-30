#if DEBUG
  import Foundation
  import SwiftData

  /// Launch options for the UI tests (debug builds only).
  ///
  /// With -ui-testing the app starts with an empty in-memory database and fresh settings, so every
  /// test sees the same app.
  enum UITesting {
    static let isActive = ProcessInfo.processInfo.arguments.contains("-ui-testing")

    /// Settings that start empty on every launch and never touch the real ones.
    static func freshDefaults() -> UserDefaults {
      let name = "com.anshulg.tern.uitesting"
      let defaults = UserDefaults(suiteName: name) ?? .standard
      defaults.removePersistentDomain(forName: name)
      return defaults
    }

    /// -sample-data loads the sample hosts, and -sample-agents puts coding agents on them.
    ///
    /// TERN_TEST_SSH_KEY (a base64 private key) becomes the default key, for tests that sign in to
    /// the test server.
    @MainActor static func prepare(_ context: ModelContext) {
      if ProcessInfo.processInfo.arguments.contains("-sample-data") {
        SampleData.insert(into: context)
      }
      if ProcessInfo.processInfo.arguments.contains("-sample-agents") {
        SampleData.insertAgents(into: context)
      }
      guard let encoded = ProcessInfo.processInfo.environment["TERN_TEST_SSH_KEY"],
        let data = Data(base64Encoded: encoded),
        let text = String(data: data, encoding: .utf8),
        let parsed = try? SSHKeyFormat.parsePrivateKey(text),
        let stored = try? KeyStore.importKey(parsed, requireUserPresence: false)
      else { return }
      let identity = IdentityRecord(
        name: "test key",
        kind: stored.kind,
        keyBits: stored.bits,
        publicKeyBlob: stored.publicBlob,
        keychainAccount: stored.account,
        requiresUserPresence: false,
        wasImported: true
      )
      identity.isDefault = true
      context.insert(identity)
      try? context.save()
    }
  }
#endif
