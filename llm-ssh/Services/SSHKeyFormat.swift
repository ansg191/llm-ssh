import CryptoExtras
import CryptoKit
import Foundation

/// OpenSSH key encodings: public key blobs, authorized_keys lines, fingerprints and private key files.
/// RSA comes from swift-crypto's CryptoExtras, since CryptoKit has none.
nonisolated enum SSHKeyFormat {
    static func ecdsaPublicBlob(curve: ECCurve, x963: Data) -> Data {
        var writer = SSHWriter()
        writer.string(curve.algorithm)
        writer.string(curve.rawValue)
        writer.bytes(x963)
        return writer.data
    }

    /// draft-sfluhrer-ssh-mldsa: string "ssh-mldsa-65", string raw FIPS 204 public key.
    static func mldsaPublicBlob(level: MLDSALevel, raw: Data) -> Data {
        var writer = SSHWriter()
        writer.string(level.algorithm)
        writer.bytes(raw)
        return writer.data
    }

    static func rsaPublicBlob(modulus: Data, exponent: Data) -> Data {
        var writer = SSHWriter()
        writer.string("ssh-rsa")
        writer.mpint(exponent)
        writer.mpint(modulus)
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

    // MARK: Private keys

    static func parsePrivateKey(_ text: String) throws -> ParsedPrivateKey {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("BEGIN OPENSSH PRIVATE KEY") {
            guard let data = pemBody(text, label: "OPENSSH PRIVATE KEY") else { throw KeyImportError.corrupt }
            return try parseOpenSSH(data)
        }
        if text.contains("BEGIN ENCRYPTED PRIVATE KEY") || text.contains("Proc-Type: 4,ENCRYPTED") {
            throw KeyImportError.encrypted
        }
        if text.contains("BEGIN DSA PRIVATE KEY") {
            throw KeyImportError.disallowed("DSA keys aren't allowed.")
        }
        if text.contains("BEGIN RSA PRIVATE KEY") || text.contains("BEGIN PRIVATE KEY") {
            // unsafe = accepts any size, so the policy below can say exactly why a small key is refused.
            if let key = try? _RSA.Signing.PrivateKey(unsafePEMRepresentation: text) {
                return try parseRSA(key, comment: "")
            }
            if text.contains("BEGIN RSA PRIVATE KEY") { throw KeyImportError.corrupt }
        }
        if text.contains("BEGIN PRIVATE KEY") || text.contains("BEGIN EC PRIVATE KEY") {
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: text) {
                return ParsedPrivateKey(key: .ecdsaP384(key), comment: "")
            }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: text) {
                return ParsedPrivateKey(key: .ecdsaP521(key), comment: "")
            }
            if (try? P256.Signing.PrivateKey(pemRepresentation: text)) != nil {
                throw KeyImportError.disallowed(KeyPolicy.p256Reason)
            }
            if let der = pemBody(text, label: "PRIVATE KEY"), der.starts(with: ed25519PKCS8Prefix) {
                throw KeyImportError.disallowed(KeyPolicy.ed25519Reason)
            }
            throw KeyImportError.unsupported("This key type")
        }
        if text.hasPrefix("ssh-") || text.hasPrefix("ecdsa-") {
            throw KeyImportError.publicKey
        }
        throw KeyImportError.notAKey
    }

    private static let openSSHMagic = Data("openssh-key-v1".utf8) + Data([0])

    private static func parseOpenSSH(_ data: Data) throws -> ParsedPrivateKey {
        guard data.starts(with: openSSHMagic) else { throw KeyImportError.corrupt }
        var reader = SSHReader(data.dropFirst(openSSHMagic.count))
        let cipher = try reader.readString()
        _ = try reader.readString() // kdf name
        _ = try reader.readBytes() // kdf options
        guard cipher == "none" else { throw KeyImportError.encrypted }
        guard try reader.readUInt32() == 1 else { throw KeyImportError.unsupported("Files with more than one key") }
        _ = try reader.readBytes() // public key, repeated in the private section

        var section = SSHReader(try reader.readBytes())
        guard try section.readUInt32() == section.readUInt32() else { throw KeyImportError.corrupt }
        let type = try section.readString()
        switch type {
        case "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard let curve = ECCurve(rawValue: try section.readString()), curve.algorithm == type else {
                throw KeyImportError.corrupt
            }
            let point = try section.readBytes()
            let scalar = try section.readBytes().drop { $0 == 0 } // mpint may carry a leading zero
            let comment = try section.readString()
            guard scalar.count <= curve.scalarSize else { throw KeyImportError.corrupt }
            let raw = Data(repeating: 0, count: curve.scalarSize - scalar.count) + scalar
            let key: ParsedPrivateKey.Key
            switch curve {
            case .p384:
                let p = try P384.Signing.PrivateKey(rawRepresentation: raw)
                guard p.publicKey.x963Representation == point else { throw KeyImportError.corrupt }
                key = .ecdsaP384(p)
            case .p521:
                let p = try P521.Signing.PrivateKey(rawRepresentation: raw)
                guard p.publicKey.x963Representation == point else { throw KeyImportError.corrupt }
                key = .ecdsaP521(p)
            }
            return ParsedPrivateKey(key: key, comment: comment)
        case "ssh-rsa":
            let n = try section.readBytes()
            let e = try section.readBytes()
            let d = try section.readBytes()
            _ = try section.readBytes() // iqmp; recomputed from p and q
            let p = try section.readBytes()
            let q = try section.readBytes()
            let comment = try section.readString()
            try KeyPolicy.checkRSA(bits: KeyPolicy.bitLength(n))
            // OpenSSH omits dP and dQ; CryptoExtras derives them.
            guard let key = try? _RSA.Signing.PrivateKey(n: n, e: e, d: d, p: p, q: q) else { throw KeyImportError.corrupt }
            return try parseRSA(key, comment: comment)
        case "ssh-ed25519":
            throw KeyImportError.disallowed(KeyPolicy.ed25519Reason)
        case "ecdsa-sha2-nistp256":
            throw KeyImportError.disallowed(KeyPolicy.p256Reason)
        case "ssh-dss":
            throw KeyImportError.disallowed("DSA keys aren't allowed.")
        default:
            throw KeyImportError.unsupported("\(type) keys")
        }
    }

    /// Enforces the size floor, checks the key really signs, and builds its public blob.
    private static func parseRSA(_ key: _RSA.Signing.PrivateKey, comment: String) throws -> ParsedPrivateKey {
        try KeyPolicy.checkRSA(bits: key.keySizeInBits)
        let probe = Data("tern-import-check".utf8)
        guard let signature = try? key.signature(for: probe, padding: .PSS),
              key.publicKey.isValidSignature(signature, for: probe, padding: .PSS),
              let primitives = try? key.publicKey.getKeyPrimitives()
        else { throw KeyImportError.corrupt }
        return ParsedPrivateKey(
            key: .rsa(pkcs1: key.derRepresentation, bits: key.keySizeInBits,
                      publicBlob: rsaPublicBlob(modulus: primitives.modulus, exponent: primitives.publicExponent)),
            comment: comment
        )
    }

    /// PKCS#8 header of an Ed25519 key (RFC 8410), used only to name it in the rejection.
    private static let ed25519PKCS8Prefix = Data([0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70])

    private static func pemBody(_ text: String, label: String) -> Data? {
        guard let start = text.range(of: "-----BEGIN \(label)-----"),
              let end = text.range(of: "-----END \(label)-----", range: start.upperBound..<text.endIndex)
        else { return nil }
        let body = text[start.upperBound..<end.lowerBound]
            .split(separator: "\n")
            .filter { !$0.contains(":") } // skip PEM headers
            .joined()
            .filter { !$0.isWhitespace }
        return Data(base64Encoded: String(body))
    }
}

nonisolated enum MLDSALevel: String, CaseIterable {
    case mldsa44 = "ssh-mldsa-44"
    case mldsa65 = "ssh-mldsa-65"
    case mldsa87 = "ssh-mldsa-87"

    var algorithm: String { rawValue }

    /// FIPS 204 public key sizes.
    var publicKeySize: Int {
        switch self {
        case .mldsa44: 1312
        case .mldsa65: 1952
        case .mldsa87: 2592
        }
    }
}

nonisolated enum ECCurve: String {
    case p384 = "nistp384"
    case p521 = "nistp521"

    var algorithm: String { "ecdsa-sha2-\(rawValue)" }
    var scalarSize: Int { self == .p384 ? 48 : 66 }
}

/// Which SSH keys Tern accepts: post-quantum ML-DSA, ECDSA P-384/P-521, or RSA >= 3072 bits. No 256-bit curves.
nonisolated enum KeyPolicy {
    static let minimumRSABits = 3072
    static let ed25519Reason = "Ed25519 is a 256-bit elliptic-curve key, which isn't allowed."
    static let p256Reason = "ECDSA P-256 is a 256-bit elliptic-curve key, which isn't allowed."
    static let summary = "Allowed: ML-DSA, ECDSA P-384 or P-521, or RSA with at least 3072 bits."

    static func checkRSA(bits: Int) throws {
        guard bits >= minimumRSABits else {
            throw KeyImportError.disallowed("This RSA key is \(bits) bits; the minimum is \(minimumRSABits).")
        }
    }

    /// Bit length of a big-endian unsigned integer (an RSA modulus).
    static func bitLength(_ bigEndian: Data) -> Int {
        let bytes = bigEndian.drop { $0 == 0 }
        guard let first = bytes.first else { return 0 }
        return bytes.count * 8 - first.leadingZeroBitCount
    }

    /// Why a stored public key breaks the policy, or nil if it's fine.
    static func violation(forPublicBlob blob: Data) -> String? {
        var reader = SSHReader(blob)
        guard let type = try? reader.readString() else { return "The key can't be read." }
        switch type {
        case "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            return nil
        case let type where MLDSALevel(rawValue: type) != nil:
            let level = MLDSALevel(rawValue: type)!
            return (try? reader.readBytes())?.count == level.publicKeySize ? nil : "The key can't be read."
        case "ssh-rsa":
            _ = try? reader.readBytes() // e
            guard let modulus = try? reader.readBytes() else { return "The key can't be read." }
            let bits = bitLength(modulus)
            return bits >= minimumRSABits ? nil : "RSA \(bits)-bit keys are below the \(minimumRSABits)-bit minimum."
        case "ssh-ed25519": return ed25519Reason
        case "ecdsa-sha2-nistp256": return p256Reason
        default: return "\(type) keys aren't allowed."
        }
    }
}

nonisolated struct ParsedPrivateKey {
    enum Key {
        case ecdsaP384(P384.Signing.PrivateKey)
        case ecdsaP521(P521.Signing.PrivateKey)
        case rsa(pkcs1: Data, bits: Int, publicBlob: Data)
    }

    let key: Key
    let comment: String

    var algorithmName: String {
        switch key {
        case .ecdsaP384: "ECDSA P-384"
        case .ecdsaP521: "ECDSA P-521"
        case .rsa(_, let bits, _): "RSA \(bits)"
        }
    }

    var publicBlob: Data {
        switch key {
        case .ecdsaP384(let key): SSHKeyFormat.ecdsaPublicBlob(curve: .p384, x963: key.publicKey.x963Representation)
        case .ecdsaP521(let key): SSHKeyFormat.ecdsaPublicBlob(curve: .p521, x963: key.publicKey.x963Representation)
        case .rsa(_, _, let blob): blob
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
}

/// Writes the SSH wire format (RFC 4251): uint32 lengths, big-endian.
nonisolated struct SSHWriter {
    private(set) var data = Data()

    mutating func uint32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func bytes(_ bytes: Data) {
        uint32(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func string(_ string: String) {
        bytes(Data(string.utf8))
    }

    /// Positive multi-precision integer: minimal big-endian, with a 0x00 pad if the top bit is set.
    mutating func mpint(_ magnitude: Data) {
        var value = Data(magnitude.drop { $0 == 0 })
        if let first = value.first, first & 0x80 != 0 { value.insert(0, at: 0) }
        bytes(value)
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
