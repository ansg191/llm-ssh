import CryptoKit
import Foundation
import NIOSSH

/// Turns a stored identity into a key swift-nio-ssh can sign with.
nonisolated enum SSHIdentityLoader {
    struct Snapshot: Sendable {
        let name: String
        let kind: KeyKind?
        let typeName: String
        let keychainAccount: String
        let isAllowed: Bool
    }

    /// Reads the private key from the Keychain. May show Face ID, so call it off the main actor.
    static func privateKey(for identity: Snapshot, host: String) throws -> NIOSSHPrivateKey {
        guard identity.isAllowed else {
            throw SSHClientError.connectFailed("The key \u{201C}\(identity.name)\u{201D} isn't allowed by your key policy. Pick another key for this host.")
        }
        switch identity.kind {
        case .ecdsaP384, .ecdsaP521:
            break
        default:
            throw SSHClientError.unsupportedKey(identity.typeName)
        }
        guard let secret = try Keychain.get(
            service: KeyStore.service,
            account: identity.keychainAccount,
            reason: "Sign in to \(host) with \u{201C}\(identity.name)\u{201D}"
        ) else {
            throw SSHClientError.connectFailed("The private key for \u{201C}\(identity.name)\u{201D} is missing from this device's Keychain.")
        }
        switch identity.kind {
        case .ecdsaP384: return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: secret))
        case .ecdsaP521: return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: secret))
        default: throw SSHClientError.unsupportedKey(identity.typeName)
        }
    }
}

extension IdentityRecord {
    var loaderSnapshot: SSHIdentityLoader.Snapshot {
        .init(name: name, kind: kind, typeName: typeName, keychainAccount: keychainAccount, isAllowed: isAllowed)
    }
}
