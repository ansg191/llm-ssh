import Foundation

/// The key exchange that a connection negotiated. Rust picks it (rust/src/algorithms.rs): a
/// post-quantum hybrid if the server has one, else ECDH P-384 or P-521, and nothing weaker.
nonisolated struct KeyExchange: Equatable, Sendable {
    /// Its SSH name, such as "ecdh-sha2-nistp384".
    let algorithm: String

    var displayName: String {
        switch algorithm {
        case "mlkem1024nistp384-sha384": "ML-KEM-1024 + P-384"
        case "mlkem768x25519-sha256": "ML-KEM-768 + X25519"
        case "ecdh-sha2-nistp384": "ECDH P-384"
        case "ecdh-sha2-nistp521": "ECDH P-521"
        default: algorithm
        }
    }

    /// Whether someone who records the session today and gets a quantum computer later still can't read it.
    var isPostQuantum: Bool { algorithm.hasPrefix("mlkem") }
}
