import CryptoExtras
import CryptoKit
import Foundation
import LocalAuthentication
import Security

nonisolated enum KeychainError: LocalizedError {
    case status(OSStatus)
    case accessControl

    var errorDescription: String? {
        switch self {
        case .status(let status):
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)."
        case .accessControl:
            "Couldn't set up Keychain access control."
        }
    }
}

/// Minimal generic-password wrapper. Items stay on this device (no iCloud Keychain sync).
nonisolated enum Keychain {
    static func set(_ data: Data, service: String, account: String, accessControl: SecAccessControl? = nil) throws {
        try delete(service: service, account: account)
        var query = baseQuery(service: service, account: account)
        query[kSecValueData as String] = data
        if let accessControl {
            query[kSecAttrAccessControl as String] = accessControl
        } else {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    /// Reads an item. Items protected by user presence will prompt for Face ID or the passcode.
    static func get(service: String, account: String, reason: String? = nil) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        if let reason {
            let context = LAContext()
            context.localizedReason = reason
            query[kSecUseAuthenticationContext as String] = context
        }
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw KeychainError.status(status)
        }
    }

    static func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

/// Creates, imports and deletes SSH private keys. Only public keys leave this type.
///
/// Private keys sit in the Keychain as generic passwords, on this device only:
/// raw scalars for ECDSA, PKCS#1 DER for RSA, and for Secure Enclave keys the
/// enclave-wrapped blob, which only this device's Secure Enclave can use.
nonisolated enum KeyStore {
    static let service = "com.anshulg.tern.identity"

    static var secureEnclaveAvailable: Bool { SecureEnclave.isAvailable }

    struct StoredKey: Sendable {
        let kind: KeyKind
        let bits: Int
        let publicBlob: Data
        let account: String
    }

    /// RSA generation is slow (seconds for 4096 bits), so call this off the main actor.
    static func generate(_ spec: KeySpec, requireUserPresence: Bool) throws -> StoredKey {
        let account = UUID().uuidString
        switch spec {
        case .secureEnclaveMLDSA65:
            let key = try SecureEnclave.MLDSA65.PrivateKey(accessControl: enclaveAccessControl(requireUserPresence))
            try storeSecret(key.dataRepresentation, account: account, requireUserPresence: false)
            return StoredKey(kind: .secureEnclaveMLDSA65, bits: 0,
                             publicBlob: SSHKeyFormat.mldsaPublicBlob(level: .mldsa65, raw: key.publicKey.rawRepresentation),
                             account: account)
        case .secureEnclaveMLDSA87:
            let key = try SecureEnclave.MLDSA87.PrivateKey(accessControl: enclaveAccessControl(requireUserPresence))
            try storeSecret(key.dataRepresentation, account: account, requireUserPresence: false)
            return StoredKey(kind: .secureEnclaveMLDSA87, bits: 0,
                             publicBlob: SSHKeyFormat.mldsaPublicBlob(level: .mldsa87, raw: key.publicKey.rawRepresentation),
                             account: account)
        case .ecdsaP384:
            let key = P384.Signing.PrivateKey()
            try storeSecret(key.rawRepresentation, account: account, requireUserPresence: requireUserPresence)
            return StoredKey(kind: .ecdsaP384, bits: 384,
                             publicBlob: SSHKeyFormat.ecdsaPublicBlob(curve: .p384, x963: key.publicKey.x963Representation),
                             account: account)
        case .ecdsaP521:
            let key = P521.Signing.PrivateKey()
            try storeSecret(key.rawRepresentation, account: account, requireUserPresence: requireUserPresence)
            return StoredKey(kind: .ecdsaP521, bits: 521,
                             publicBlob: SSHKeyFormat.ecdsaPublicBlob(curve: .p521, x963: key.publicKey.x963Representation),
                             account: account)
        case .rsa3072, .rsa4096:
            let key = try _RSA.Signing.PrivateKey(keySize: _RSA.Signing.KeySize(bitCount: spec.bits))
            let primitives = try key.publicKey.getKeyPrimitives()
            try storeSecret(key.derRepresentation, account: account, requireUserPresence: requireUserPresence)
            return StoredKey(kind: .rsa, bits: spec.bits,
                             publicBlob: SSHKeyFormat.rsaPublicBlob(modulus: primitives.modulus, exponent: primitives.publicExponent),
                             account: account)
        }
    }

    static func importKey(_ parsed: ParsedPrivateKey, requireUserPresence: Bool) throws -> StoredKey {
        let account = UUID().uuidString
        switch parsed.key {
        case .ecdsaP384(let key):
            try storeSecret(key.rawRepresentation, account: account, requireUserPresence: requireUserPresence)
            return StoredKey(kind: .ecdsaP384, bits: 384, publicBlob: parsed.publicBlob, account: account)
        case .ecdsaP521(let key):
            try storeSecret(key.rawRepresentation, account: account, requireUserPresence: requireUserPresence)
            return StoredKey(kind: .ecdsaP521, bits: 521, publicBlob: parsed.publicBlob, account: account)
        case .rsa(let der, let bits, let blob):
            try storeSecret(der, account: account, requireUserPresence: requireUserPresence)
            return StoredKey(kind: .rsa, bits: bits, publicBlob: blob, account: account)
        }
    }

    static func deleteKey(account: String) {
        try? Keychain.delete(service: service, account: account)
    }

    private static func storeSecret(_ secret: Data, account: String, requireUserPresence: Bool) throws {
        let control = requireUserPresence ? try accessControl([.userPresence]) : nil
        try Keychain.set(secret, service: service, account: account, accessControl: control)
    }

    /// The enclave itself enforces Face ID / passcode on every signature when asked to.
    private static func enclaveAccessControl(_ requireUserPresence: Bool) throws -> SecAccessControl {
        try accessControl(requireUserPresence ? [.privateKeyUsage, .userPresence] : [.privateKeyUsage])
    }

    private static func accessControl(_ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        guard let control = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, nil) else {
            throw KeychainError.accessControl
        }
        return control
    }
}
