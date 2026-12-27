import CryptoKit
import Foundation
import LocalAuthentication

/// Turns a stored identity into a key that can sign in.
nonisolated enum SSHIdentityLoader {
  struct Snapshot: Sendable {
    let name: String
    let kind: KeyKind?
    let typeName: String
    let keychainAccount: String
    let isAllowed: Bool
  }

  /// Reads the private key from the Keychain.
  ///
  /// May show Face ID, so call it off the main actor. Secure Enclave keys ask when they sign
  /// instead, since they never leave the enclave.
  static func signingKey(for identity: Snapshot, host: String) throws -> SigningKey {
    guard identity.isAllowed else {
      throw SSHClientError.connectFailed(
        """
        The key “\(identity.name)” isn't allowed by your key policy. Pick another key \
        for this host.
        """
      )
    }
    guard let kind = identity.kind else { throw SSHClientError.unsupportedKey(identity.typeName) }
    let reason = "Sign in to \(host) with “\(identity.name)”"
    guard
      let secret = try Keychain.get(
        service: KeyStore.service,
        account: identity.keychainAccount,
        reason: reason
      )
    else {
      throw SSHClientError.connectFailed(
        "The private key for “\(identity.name)” is missing from this device's Keychain."
      )
    }
    switch kind {
    case .ecdsaP384, .ecdsaP521, .rsa:
      return try SigningKey.load(kind, secret: secret)
    case .secureEnclaveMLDSA65:
      let key = try SecureEnclave.MLDSA65.PrivateKey(
        dataRepresentation: secret,
        authenticationContext: context(reason)
      )
      return try .external(
        publicBlob: SSHKeyFormat.mldsaPublicBlob(
          level: .mldsa65,
          raw: key.publicKey.rawRepresentation
        )
      ) {
        try key.signature(for: $0)
      }
    case .secureEnclaveMLDSA87:
      let key = try SecureEnclave.MLDSA87.PrivateKey(
        dataRepresentation: secret,
        authenticationContext: context(reason)
      )
      return try .external(
        publicBlob: SSHKeyFormat.mldsaPublicBlob(
          level: .mldsa87,
          raw: key.publicKey.rawRepresentation
        )
      ) {
        try key.signature(for: $0)
      }
    }
  }

  private static func context(_ reason: String) -> LAContext {
    let context = LAContext()
    context.localizedReason = reason
    return context
  }
}

extension IdentityRecord {
  var loaderSnapshot: SSHIdentityLoader.Snapshot {
    SSHIdentityLoader.Snapshot(
      name: name,
      kind: kind,
      typeName: typeName,
      keychainAccount: keychainAccount,
      isAllowed: isAllowed
    )
  }
}
