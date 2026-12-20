import Foundation
import NIOSSH

nonisolated enum HostKeyError: LocalizedError, Equatable {
    /// The server presented a different key than the one stored for it.
    case mismatch(stored: String, presented: String, keyType: String)
    case rejected

    var errorDescription: String? {
        switch self {
        case .mismatch:
            "The server's host key has changed. This can mean someone is intercepting the connection."
        case .rejected:
            SSHClientError.hostKeyRejected.errorDescription
        }
    }
}

/// A server host key in OpenSSH form.
nonisolated struct PresentedHostKey: Sendable, Equatable {
    let keyType: String
    let blob: Data

    init(keyType: String, blob: Data) {
        self.keyType = keyType
        self.blob = blob
    }

    init(_ key: NIOSSHPublicKey) {
        let parts = String(openSSHPublicKey: key).split(separator: " ")
        keyType = parts.first.map(String.init) ?? "unknown"
        blob = parts.count > 1 ? Data(base64Encoded: String(parts[1])) ?? Data() : Data()
    }

    var fingerprint: String { SSHKeyFormat.fingerprint(blob) }
}

/// Trust-on-first-use decisions, kept free of storage so they can be tested.
nonisolated enum HostKeyTrust: Equatable {
    case trusted
    case unknown
    case changed(storedFingerprint: String)

    /// The known_hosts identity of a server: OpenSSH uses "[host]:port" for non-default ports.
    static func identity(host: String, port: Int) -> String {
        let host = host.lowercased()
        return port == 22 ? host : "[\(host)]:\(port)"
    }

    /// Like OpenSSH, a stored key of the same type must match exactly. A key of a type we've never
    /// stored for this server is treated as new rather than changed.
    static func evaluate(presented: PresentedHostKey, stored: [PresentedHostKey]) -> HostKeyTrust {
        if stored.contains(presented) { return .trusted }
        if let sameType = stored.first(where: { $0.keyType == presented.keyType }) {
            return .changed(storedFingerprint: sameType.fingerprint)
        }
        return stored.isEmpty ? .unknown : .unknown
    }
}
