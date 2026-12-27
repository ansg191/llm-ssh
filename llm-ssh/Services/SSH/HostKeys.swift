import Foundation

nonisolated enum HostKeyError: LocalizedError, Equatable {
    /// The server presented a different key than the one stored for it.
    case mismatch(stored: PresentedHostKey, presented: PresentedHostKey)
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

    var fingerprint: String { SSHKeyFormat.fingerprint(blob) }
}

/// Trust-on-first-use decisions, kept free of storage so they can be tested.
nonisolated enum HostKeyTrust: Equatable {
    case trusted
    case unknown
    case changed(from: PresentedHostKey)

    /// The known_hosts identity of a server: OpenSSH uses "[host]:port" for non-default ports.
    static func identity(host: String, port: Int) -> String {
        let host = host.lowercased()
        return port == 22 ? host : "[\(host)]:\(port)"
    }

    /// Only a server without any stored key is unknown. A different type of key counts as a change:
    /// Tern always asks for the types in the same order, so a server shows the same one every time,
    /// and someone in the middle could offer another type to pass for a first connection.
    static func evaluate(presented: PresentedHostKey, stored: [PresentedHostKey]) -> HostKeyTrust {
        if stored.contains(presented) { return .trusted }
        guard let old = stored.first(where: { $0.keyType == presented.keyType }) ?? stored.first else { return .unknown }
        return .changed(from: old)
    }
}
