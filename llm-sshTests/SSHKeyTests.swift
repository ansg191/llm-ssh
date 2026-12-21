import CryptoKit
import Foundation
import Testing
@testable import llm_ssh

/// Wraps a private section in an unencrypted OpenSSH key file, the way ssh-keygen writes one.
private func openSSHFile(publicBlob: Data, section: (inout SSHWriter) -> Void, cipher: String = "none") -> String {
    var inner = SSHWriter()
    inner.uint32(0x5EED_5EED)
    inner.uint32(0x5EED_5EED)
    section(&inner)
    var padded = inner.data
    var pad: UInt8 = 1
    while padded.count % 8 != 0 {
        padded.append(pad)
        pad += 1
    }
    var file = SSHWriter()
    file.string(cipher)
    file.string("none")
    file.bytes(Data())
    file.uint32(1)
    file.bytes(publicBlob)
    file.bytes(padded)
    let body = (Data("openssh-key-v1".utf8) + Data([0]) + file.data)
        .base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----\n"
}

private func ecdsaFile(type: String, curve: String, point: Data, scalar: Data, comment: String = "me@laptop") -> String {
    var blob = SSHWriter()
    blob.string(type)
    blob.string(curve)
    blob.bytes(point)
    return openSSHFile(publicBlob: blob.data) { section in
        section.string(type)
        section.string(curve)
        section.bytes(point)
        section.mpint(scalar)
        section.string(comment)
    }
}

private func blob(_ type: String, _ fields: Data...) -> Data {
    var writer = SSHWriter()
    writer.string(type)
    for field in fields { writer.bytes(field) }
    return writer.data
}

/// An RSA modulus of exactly this many bits (the value doesn't matter to the policy).
private func modulus(bits: Int) -> Data {
    var bytes = Data(repeating: 0xFF, count: bits / 8)
    bytes[0] = 0x80
    return bytes
}

@Suite("Private key import")
struct PrivateKeyImportTests {
    @Test func opensshP384() throws {
        let key = P384.Signing.PrivateKey()
        let text = ecdsaFile(type: "ecdsa-sha2-nistp384", curve: "nistp384",
                             point: key.publicKey.x963Representation, scalar: key.rawRepresentation)
        let parsed = try SSHKeyFormat.parsePrivateKey(text)
        #expect(parsed.algorithmName == "ECDSA P-384")
        #expect(parsed.comment == "me@laptop")
        #expect(parsed.publicBlob == SSHKeyFormat.ecdsaPublicBlob(curve: .p384, x963: key.publicKey.x963Representation))
    }

    @Test func opensshP521() throws {
        let key = P521.Signing.PrivateKey()
        let text = ecdsaFile(type: "ecdsa-sha2-nistp521", curve: "nistp521",
                             point: key.publicKey.x963Representation, scalar: key.rawRepresentation)
        let parsed = try SSHKeyFormat.parsePrivateKey(text)
        #expect(parsed.algorithmName == "ECDSA P-521")
        #expect(KeyPolicy.violation(forPublicBlob: parsed.publicBlob) == nil)
    }

    @Test func opensshPointMustMatchScalar() {
        let key = P384.Signing.PrivateKey()
        let other = P384.Signing.PrivateKey()
        let text = ecdsaFile(type: "ecdsa-sha2-nistp384", curve: "nistp384",
                             point: other.publicKey.x963Representation, scalar: key.rawRepresentation)
        #expect(throws: KeyImportError.corrupt) { try SSHKeyFormat.parsePrivateKey(text) }
    }

    @Test func opensshP256IsRefused() {
        let key = P256.Signing.PrivateKey()
        let text = ecdsaFile(type: "ecdsa-sha2-nistp256", curve: "nistp256",
                             point: key.publicKey.x963Representation, scalar: key.rawRepresentation)
        #expect(throws: KeyImportError.disallowed(KeyPolicy.p256Reason)) { try SSHKeyFormat.parsePrivateKey(text) }
    }

    @Test func opensshEd25519IsRefused() {
        let key = Curve25519.Signing.PrivateKey()
        let pub = blob("ssh-ed25519", key.publicKey.rawRepresentation)
        let text = openSSHFile(publicBlob: pub) { section in
            section.string("ssh-ed25519")
            section.bytes(key.publicKey.rawRepresentation)
            section.bytes(key.rawRepresentation + key.publicKey.rawRepresentation)
            section.string("")
        }
        #expect(throws: KeyImportError.disallowed(KeyPolicy.ed25519Reason)) { try SSHKeyFormat.parsePrivateKey(text) }
    }

    @Test func opensshEncryptedIsRefused() {
        let text = openSSHFile(publicBlob: Data(), section: { $0.string("ecdsa-sha2-nistp384") }, cipher: "aes256-ctr")
        #expect(throws: KeyImportError.encrypted) { try SSHKeyFormat.parsePrivateKey(text) }
    }

    @Test func pemP384() throws {
        let key = P384.Signing.PrivateKey()
        let parsed = try SSHKeyFormat.parsePrivateKey(key.pemRepresentation)
        #expect(parsed.algorithmName == "ECDSA P-384")
        #expect(parsed.publicBlob == SSHKeyFormat.ecdsaPublicBlob(curve: .p384, x963: key.publicKey.x963Representation))
    }

    @Test func pemP256IsRefused() {
        #expect(throws: KeyImportError.disallowed(KeyPolicy.p256Reason)) {
            try SSHKeyFormat.parsePrivateKey(P256.Signing.PrivateKey().pemRepresentation)
        }
    }

    @Test func pemEd25519IsRefused() {
        // PKCS#8 (RFC 8410): header, OCTET STRING wrapping the 32-byte seed.
        let der = Data([0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20])
            + Curve25519.Signing.PrivateKey().rawRepresentation
        let pem = "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----"
        #expect(throws: KeyImportError.disallowed(KeyPolicy.ed25519Reason)) { try SSHKeyFormat.parsePrivateKey(pem) }
    }

    @Test(arguments: [
        ("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA me@laptop", KeyImportError.publicKey),
        ("ecdsa-sha2-nistp384 AAAA me@laptop", .publicKey),
        ("hello", .notAKey),
        ("-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----", .encrypted),
        ("-----BEGIN DSA PRIVATE KEY-----\nAAAA\n-----END DSA PRIVATE KEY-----", .disallowed("DSA keys aren't allowed.")),
        ("-----BEGIN OPENSSH PRIVATE KEY-----\n!!!\n-----END OPENSSH PRIVATE KEY-----", .corrupt),
    ])
    func refusals(text: String, error: KeyImportError) {
        #expect(throws: error) { try SSHKeyFormat.parsePrivateKey(text) }
    }
}

@Suite("Key policy")
struct KeyPolicyTests {
    @Test func allowedKeys() {
        let p384 = P384.Signing.PrivateKey().publicKey.x963Representation
        let p521 = P521.Signing.PrivateKey().publicKey.x963Representation
        #expect(KeyPolicy.violation(forPublicBlob: SSHKeyFormat.ecdsaPublicBlob(curve: .p384, x963: p384)) == nil)
        #expect(KeyPolicy.violation(forPublicBlob: SSHKeyFormat.ecdsaPublicBlob(curve: .p521, x963: p521)) == nil)
        for level in MLDSALevel.allCases {
            let raw = Data(repeating: 7, count: level.publicKeySize)
            #expect(KeyPolicy.violation(forPublicBlob: SSHKeyFormat.mldsaPublicBlob(level: level, raw: raw)) == nil)
        }
        let rsa3072 = SSHKeyFormat.rsaPublicBlob(modulus: modulus(bits: 3072), exponent: Data([1, 0, 1]))
        #expect(KeyPolicy.violation(forPublicBlob: rsa3072) == nil)
    }

    @Test func refusedKeys() {
        let p256 = P256.Signing.PrivateKey().publicKey.x963Representation
        let ed25519 = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        #expect(KeyPolicy.violation(forPublicBlob: blob("ecdsa-sha2-nistp256", Data("nistp256".utf8), p256)) == KeyPolicy.p256Reason)
        #expect(KeyPolicy.violation(forPublicBlob: blob("ssh-ed25519", ed25519)) == KeyPolicy.ed25519Reason)
        let rsa2048 = SSHKeyFormat.rsaPublicBlob(modulus: modulus(bits: 2048), exponent: Data([1, 0, 1]))
        #expect(KeyPolicy.violation(forPublicBlob: rsa2048) == "RSA 2048-bit keys are below the 3072-bit minimum.")
        #expect(KeyPolicy.violation(forPublicBlob: blob("ssh-dss", Data([1]))) == "ssh-dss keys aren't allowed.")
        #expect(KeyPolicy.violation(forPublicBlob: SSHKeyFormat.mldsaPublicBlob(level: .mldsa65, raw: Data(count: 10))) == "The key can't be read.")
        #expect(KeyPolicy.violation(forPublicBlob: Data([0, 0, 0, 9, 1])) == "The key can't be read.")
    }

    @Test func rsaFloor() throws {
        #expect(throws: KeyImportError.self) { try KeyPolicy.checkRSA(bits: 2048) }
        try KeyPolicy.checkRSA(bits: 3072)
        try KeyPolicy.checkRSA(bits: 4096)
    }

    @Test(arguments: [
        (Data(), 0), (Data([0]), 0), (Data([1]), 1), (Data([0, 0, 1]), 1), (Data([0x80, 0]), 16), (Data([0x7F, 0xFF]), 15),
    ])
    func bitLength(bytes: Data, bits: Int) {
        #expect(KeyPolicy.bitLength(bytes) == bits)
    }
}

@Suite("SSH wire format")
struct SSHWireFormatTests {
    @Test func mpintIsMinimalAndPositive() {
        var writer = SSHWriter()
        writer.mpint(Data([0x00, 0x00, 0x80, 0x01]))
        #expect(writer.data == Data([0, 0, 0, 3, 0x00, 0x80, 0x01]))
        var small = SSHWriter()
        small.mpint(Data([0x00, 0x7F]))
        #expect(small.data == Data([0, 0, 0, 1, 0x7F]))
    }

    @Test func readerRoundTrip() throws {
        var writer = SSHWriter()
        writer.uint32(42)
        writer.string("ssh-mldsa-65")
        writer.bytes(Data([9, 8, 7]))
        var reader = SSHReader(writer.data)
        #expect(try reader.readUInt32() == 42)
        #expect(try reader.readString() == "ssh-mldsa-65")
        #expect(try reader.readBytes() == Data([9, 8, 7]))
        #expect(throws: KeyImportError.corrupt) { try reader.readUInt32() }
    }

    @Test func readerRejectsLengthPastEnd() {
        var reader = SSHReader(Data([0, 0, 0, 10, 1, 2]))
        #expect(throws: KeyImportError.corrupt) { try reader.readBytes() }
    }

    @Test func publicKeyLineAndFingerprint() {
        let key = SSHKeyFormat.ecdsaPublicBlob(curve: .p384, x963: P384.Signing.PrivateKey().publicKey.x963Representation)
        #expect(SSHKeyFormat.algorithm(of: key) == "ecdsa-sha2-nistp384")
        #expect(SSHKeyFormat.publicKeyLine(key, comment: "me") == "ecdsa-sha2-nistp384 \(key.base64EncodedString()) me")
        #expect(SSHKeyFormat.publicKeyLine(key, comment: "") == "ecdsa-sha2-nistp384 \(key.base64EncodedString())")
        let fingerprint = SSHKeyFormat.fingerprint(key)
        #expect(fingerprint.hasPrefix("SHA256:"))
        #expect(fingerprint.count == 7 + 43)   // 32 bytes of unpadded base64
        #expect(!fingerprint.contains("="))
    }
}
