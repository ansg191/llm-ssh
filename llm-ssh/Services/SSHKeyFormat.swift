import CryptoKit
import Foundation
import TernSSH

/// OpenSSH key encodings: public key blobs, authorized_keys lines, fingerprints and private key files.
nonisolated enum SSHKeyFormat {
    /// draft-sfluhrer-ssh-mldsa: string "ssh-mldsa-65", string raw FIPS 204 public key.
    static func mldsaPublicBlob(level: MLDSALevel, raw: Data) -> Data {
        var writer = SSHWriter()
        writer.string(level.algorithm)
        writer.bytes(raw)
        return writer.data
    }

    static func algorithm(of blob: Data) -> String? {
        var reader = SSHReader(blob)
        return try? reader.readString()
    }

    /// The line to paste into ~/.ssh/authorized_keys.
    static func publicKeyLine(_ blob: Data, comment: String?) -> String {
        let type = algorithm(of: blob) ?? "unknown"
        let line = "\(type) \(blob.base64EncodedString())"
        guard let comment, !comment.isEmpty else { return line }
        return "\(line) \(comment)"
    }

    /// Same format as ssh-keygen -l: SHA256 of the blob, unpadded base64.
    static func fingerprint(_ blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    /// Reads an OpenSSH, PKCS#8, SEC1 or PKCS#1 private key without a passphrase, and applies the
    /// key policy. Throws `KeyImportError`.
    static func parsePrivateKey(_ text: String) throws -> ParsedPrivateKey {
        let (key, comment) = try SigningKey.parse(text)
        return ParsedPrivateKey(key: key, comment: comment)
    }
}

nonisolated enum MLDSALevel: String, CaseIterable {
    case mldsa44 = "ssh-mldsa-44"
    case mldsa65 = "ssh-mldsa-65"
    case mldsa87 = "ssh-mldsa-87"

    var algorithm: String { rawValue }
}

/// Which SSH keys people can sign in with: post-quantum ML-DSA, ECDSA P-384/P-521, or RSA >= 3072 bits.
/// No 256-bit curves. Rust enforces it whenever a key is made, imported or used (rust/src/keys.rs).
nonisolated enum KeyPolicy {
    static let summary = "Allowed: ML-DSA, ECDSA P-384 or P-521, or RSA with at least 3072 bits."

    /// Why a stored public key breaks the policy, or nil if it's fine.
    static func violation(forPublicBlob blob: Data) -> String? {
        let reason = unsafe blob.withSlice(tern_key_policy_violation).take { unsafe String(decoding: $0, as: UTF8.self) }
        return reason.isEmpty ? nil : reason
    }
}

nonisolated struct ParsedPrivateKey: Sendable {
    let key: SigningKey
    let comment: String

    var publicBlob: Data { key.publicBlob }

    var algorithmName: String {
        switch key.kind {
        case .ecdsaP384, .ecdsaP521: "ECDSA P-\(key.bits)"
        case .rsa: "RSA \(key.bits)"
        case .secureEnclaveMLDSA65: "ML-DSA-65"
        case .secureEnclaveMLDSA87: "ML-DSA-87"
        }
    }
}

nonisolated enum KeyImportError: LocalizedError, Equatable {
    case notAKey
    case publicKey
    case encrypted
    case corrupt
    case unsupported(String)
    case disallowed(String)

    var errorDescription: String? {
        switch self {
        case .notAKey: "That doesn't look like a private key."
        case .publicKey: "That's a public key. Pick the private key file, the one without .pub."
        case .encrypted: "Passphrase-protected keys aren't supported yet."
        case .corrupt: "The key file is damaged or in a format Tern doesn't understand."
        case .unsupported(let what): "\(what) aren't supported. \(KeyPolicy.summary)"
        case .disallowed(let reason): "\(reason) \(KeyPolicy.summary)"
        }
    }

    /// Rust's reason for turning a key down, in the app's terms.
    static func explaining(_ error: RustError) -> any Error {
        switch error.code {
        case TernErrorCode_KeyNotPrivateKey: KeyImportError.notAKey
        case TernErrorCode_KeyIsPublic: KeyImportError.publicKey
        case TernErrorCode_KeyEncrypted: KeyImportError.encrypted
        case TernErrorCode_KeyCorrupt: KeyImportError.corrupt
        case TernErrorCode_KeyUnsupported: KeyImportError.unsupported(error.detail)
        case TernErrorCode_KeyDisallowed: KeyImportError.disallowed(error.detail)
        default: SSHClientError(error)
        }
    }
}

/// Writes the SSH wire format (RFC 4251): uint32 lengths, big-endian.
nonisolated struct SSHWriter {
    private(set) var data = Data()

    mutating func uint32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { unsafe data.append(contentsOf: $0) }
    }

    mutating func bytes(_ bytes: Data) {
        uint32(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func string(_ string: String) {
        bytes(Data(string.utf8))
    }
}

nonisolated struct SSHReader {
    private let bytes: [UInt8]
    private var offset = 0

    init<D: DataProtocol>(_ data: D) {
        bytes = Array(data)
    }

    mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= bytes.count else { throw KeyImportError.corrupt }
        let value = bytes[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        offset += 4
        return value
    }

    mutating func readBytes() throws -> Data {
        let length = Int(try readUInt32())
        guard length <= bytes.count - offset else { throw KeyImportError.corrupt }
        defer { offset += length }
        return Data(bytes[offset..<offset + length])
    }

    mutating func readString() throws -> String {
        guard let string = String(data: try readBytes(), encoding: .utf8) else { throw KeyImportError.corrupt }
        return string
    }
}
