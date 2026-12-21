import Foundation
import Testing
@testable import llm_ssh

@Suite("Host key trust")
struct HostKeyTrustTests {
    let p384 = PresentedHostKey(keyType: "ecdsa-sha2-nistp384", blob: Data([1, 2, 3]))
    let p384Changed = PresentedHostKey(keyType: "ecdsa-sha2-nistp384", blob: Data([9, 9, 9]))
    let ed25519 = PresentedHostKey(keyType: "ssh-ed25519", blob: Data([4, 5, 6]))

    @Test func identity() {
        #expect(HostKeyTrust.identity(host: "Example.COM", port: 22) == "example.com")
        #expect(HostKeyTrust.identity(host: "10.0.0.5", port: 2222) == "[10.0.0.5]:2222")
    }

    @Test func decisions() {
        #expect(HostKeyTrust.evaluate(presented: p384, stored: []) == .unknown)
        #expect(HostKeyTrust.evaluate(presented: p384, stored: [ed25519, p384]) == .trusted)
        #expect(HostKeyTrust.evaluate(presented: p384Changed, stored: [p384]) == .changed(storedFingerprint: p384.fingerprint))
        // A key type never seen for this server is new, not changed.
        #expect(HostKeyTrust.evaluate(presented: ed25519, stored: [p384]) == .unknown)
    }
}

@Suite("Key exchange policy")
struct KexPolicyTests {
    @Test func picksTheFirstClientAlgorithmTheServerHas() throws {
        #expect(try KexPolicy.check(serverOffer: ["ecdh-sha2-nistp256", "ecdh-sha2-nistp384"]) == "ecdh-sha2-nistp384")
        #expect(try KexPolicy.check(serverOffer: ["curve25519-sha256", "ecdh-sha2-nistp521"]) == "ecdh-sha2-nistp521")
    }

    @Test func refusesWeakOrMissingExchanges() {
        #expect(throws: SSHClientError.weakKeyExchange("ecdh-sha2-nistp256")) {
            try KexPolicy.check(serverOffer: ["ecdh-sha2-nistp256", "ecdh-sha2-nistp521"])
        }
        #expect(throws: SSHClientError.weakKeyExchange("curve25519-sha256")) {
            try KexPolicy.check(serverOffer: ["curve25519-sha256"])
        }
        #expect(throws: SSHClientError.noCommonKeyExchange(["diffie-hellman-group14-sha256"])) {
            try KexPolicy.check(serverOffer: ["diffie-hellman-group14-sha256"])
        }
    }
}

@Suite("Server hello parsing")
struct ServerHelloParserTests {
    private func nameList(_ names: [String]) -> [UInt8] {
        let bytes = Array(names.joined(separator: ",").utf8)
        return withUnsafeBytes(of: UInt32(bytes.count).bigEndian, Array.init) + bytes
    }

    private func hello(banner: String = "SSH-2.0-OpenSSH_9.9", messageType: UInt8 = 20,
                       kex: [String] = ["ecdh-sha2-nistp384", "curve25519-sha256"],
                       hostKeys: [String] = ["ecdsa-sha2-nistp384"]) -> [UInt8] {
        let payload = [messageType] + [UInt8](repeating: 0, count: 16) + nameList(kex) + nameList(hostKeys)
        let padding = [UInt8](repeating: 0, count: 4)
        let packetLength = UInt32(1 + payload.count + padding.count)
        let packet = withUnsafeBytes(of: packetLength.bigEndian, Array.init) + [UInt8(padding.count)] + payload + padding
        return Array("Welcome\r\n\(banner)\r\n".utf8) + packet
    }

    @Test func parsesBannerAndAlgorithms() throws {
        let outcome = try ServerHelloParser.parse(hello())
        #expect(outcome == .parsed(.init(banner: "SSH-2.0-OpenSSH_9.9",
                                         keyExchangeAlgorithms: ["ecdh-sha2-nistp384", "curve25519-sha256"],
                                         hostKeyAlgorithms: ["ecdsa-sha2-nistp384"])))
    }

    @Test func waitsForTheWholePacket() throws {
        let bytes = hello()
        for cut in [5, 20, bytes.count - 1] {
            #expect(try ServerHelloParser.parse(Array(bytes.prefix(cut))) == .needMoreData)
        }
    }

    @Test func rejectsBadInput() {
        #expect(throws: SSHClientError.unsupportedProtocol("SSH-1.5-old")) { try ServerHelloParser.parse(hello(banner: "SSH-1.5-old")) }
        #expect(throws: SSHClientError.malformedServerHello) { try ServerHelloParser.parse(hello(messageType: 21)) }
        #expect(throws: SSHClientError.malformedServerHello) {
            try ServerHelloParser.parse([UInt8](repeating: 0x41, count: ServerHelloParser.maximumBytes + 1))
        }
    }
}

@Suite("OS detection")
struct OSDetectorTests {
    @Test(arguments: [
        ("Linux 6.8.0-45-generic\nPRETTY_NAME=\"Ubuntu 24.04.1 LTS\"\nVERSION_ID=\"24.04\"\nID=ubuntu\nID_LIKE=debian", OSFamily.ubuntu, "24.04"),
        ("Linux 6.12.0\nVERSION_ID=\"13\"\nID=debian", .debian, "13"),
        ("Linux 5.14.0\nNAME=\"Rocky Linux\"\nVERSION_ID=\"9.4\"\nID=\"rocky\"", .rocky, "9.4"),
        ("Linux 6.10\nVERSION_ID=41\nID=fedora", .fedora, "41"),
        ("Linux 6.6\nID=alpine\nVERSION_ID=3.22.1", .alpine, "3.22.1"),
        ("Linux 6.11-arch1\nNAME=\"Arch Linux\"\nID=arch\nBUILD_ID=rolling", .arch, ""),
        ("Linux 6.4\nNAME=\"openSUSE Leap\"\nVERSION=\"15.6\"\nID=\"opensuse-leap\"\nPRETTY_NAME=\"openSUSE Leap 15.6\"", .other, "openSUSE Leap 15.6"),
        ("Darwin 24.1.0\n15.1", .macOS, "15.1"),
        ("FreeBSD 14.1-RELEASE\n14.1-RELEASE-p5", .freeBSD, "14.1"),
        ("FreeBSD 14.1-RELEASE", .freeBSD, "14.1"),
    ])
    func detects(output: String, family: OSFamily, version: String) {
        #expect(OSDetector.parse(output) == .init(family: family, version: version))
    }

    @Test func unknownOutput() {
        #expect(OSDetector.parse("") == nil)
        #expect(OSDetector.parse("Linux 5.10") == nil)
    }
}
