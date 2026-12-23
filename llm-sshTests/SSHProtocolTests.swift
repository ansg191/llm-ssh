import Foundation
import TernSSH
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

@Suite("Key exchange")
struct KeyExchangeTests {
    @Test(arguments: [
        ("mlkem1024nistp384-sha384", "ML-KEM-1024 + P-384", true),
        ("mlkem768x25519-sha256", "ML-KEM-768 + X25519", true),
        ("ecdh-sha2-nistp384", "ECDH P-384", false),
        ("ecdh-sha2-nistp521", "ECDH P-521", false),
    ])
    func names(algorithm: String, name: String, isPostQuantum: Bool) {
        let exchange = KeyExchange(algorithm: algorithm)
        #expect(exchange.displayName == name)
        #expect(exchange.isPostQuantum == isPostQuantum)
    }
}

/// Everything Rust can report reaches the user as a sentence.
@Suite("SSH errors")
struct SSHErrorTests {
    @Test(arguments: [
        (TernErrorCode_NoCommonKeyExchange, "The server offered: DETAIL."),
        (TernErrorCode_WeakKeyExchange, "only agree to DETAIL, a 256-bit key exchange"),
        (TernErrorCode_NoCommonCipher, "The server offered: DETAIL."),
        (TernErrorCode_NoCommonHostKey, "The server offered: DETAIL."),
        (TernErrorCode_UnsupportedProtocol, "(DETAIL)"),
        (TernErrorCode_MalformedServerHello, "may not be an SSH server"),
        (TernErrorCode_ServerSilent, "didn't respond"),
        (TernErrorCode_BadHostKeySignature, "may be tampered with"),
        (TernErrorCode_HostKeyRejected, "wasn't trusted"),
        (TernErrorCode_PublicKeyNotAccepted, "doesn't allow public key sign-in"),
        (TernErrorCode_AuthenticationFailed, "authorized_keys"),
        (TernErrorCode_MoreAuthenticationNeeded, "another sign-in step"),
        (TernErrorCode_SigningFailed, "couldn't sign in"),
        (TernErrorCode_RsaSha1Only, "SHA-1"),
        (TernErrorCode_ConnectionClosed, "was closed"),
        (TernErrorCode_TransportFailed, "was closed"),
        (TernErrorCode_ServerDisconnected, "closed the connection: DETAIL"),
        (TernErrorCode_Protocol, "SSH error: DETAIL."),
        (TernErrorCode_ChannelRefused, "refused to open a session: DETAIL."),
        (TernErrorCode_PtyRefused, "refused to open a terminal"),
        (TernErrorCode_ShellRefused, "refused to start a shell"),
        (TernErrorCode_ExecRefused, "refused to run the command"),
        (TernErrorCode_Internal, "inside Tern. DETAIL"),
    ])
    func hasASentence(code: TernErrorCode, text: String) {
        let message = SSHClientError(RustError(code: code, detail: "DETAIL")).localizedDescription
        #expect(message.localizedCaseInsensitiveContains(text), "\(message)")
    }
}

@Suite("Command output")
struct OutputCaptureTests {
    private func capture(_ chunks: [String], maxBytes: Int) -> SSHExecResult {
        var capture = OutputCapture(maxBytes: maxBytes)
        for chunk in chunks { capture.append(Array(chunk.utf8)) }
        return capture.result(exitStatus: 0)
    }

    @Test func keepsShortOutputWhole() {
        let result = capture(["abc", "defgh"], maxBytes: 8)
        #expect(result.output == "abcdefgh")
        #expect(!result.truncated)
    }

    @Test(arguments: [1, 2, 3, 7, 26])
    func keepsTheHeadAndTheTail(chunkSize: Int) {
        let text = Array("abcdefghijklmnopqrstuvwxyz")
        let chunks = stride(from: 0, to: text.count, by: chunkSize).map { String(text[$0..<min($0 + chunkSize, text.count)]) }
        let result = capture(chunks, maxBytes: 8)
        #expect(result.output == "ab\n… [18 bytes of output not kept] …\nuvwxyz")
        #expect(result.truncated)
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
