import Foundation
import Synchronization
import TernSSH

/// A private key to sign in with. Rust holds software keys and signs with them; for a Secure Enclave
/// key it calls back here.
nonisolated final class SigningKey: Sendable {
    let handle: RustHandle
    let kind: KeyKind
    /// The size of the curve or the RSA modulus. 0 for ML-DSA.
    let bits: Int
    /// The public key in OpenSSH wire format.
    let publicBlob: Data
    private let signer: ExternalSigner?

    private init(raw: OpaquePointer, signer: ExternalSigner? = nil) {
        let handle = unsafe RustHandle(owning: raw, freedBy: tern_key_free)
        kind = KeyKind(unsafe handle.use { unsafe tern_key_kind($0) })
        bits = Int(unsafe handle.use { unsafe tern_key_bits($0) })
        publicBlob = unsafe handle.use { unsafe tern_key_public_blob($0).copy }
        self.handle = handle
        self.signer = signer
    }

    /// Makes a new software key. RSA can take seconds, so call this off the main actor.
    static func generate(_ kind: KeyKind, bits: Int) throws -> SigningKey {
        try unsafe SigningKey(raw: object { unsafe tern_key_generate(kind.ternKind, UInt32(bits), $0) })
    }

    /// Loads a software key from what `secret` returned: the raw scalar for ECDSA, PKCS#1 DER for RSA.
    static func load(_ kind: KeyKind, secret: Data) throws -> SigningKey {
        try unsafe SigningKey(raw: object { error in unsafe secret.withSlice { unsafe tern_key_load(kind.ternKind, $0, error) } })
    }

    /// Reads a private key file and applies Tern's key policy. Throws `KeyImportError`.
    static func parse(_ text: String) throws -> (key: SigningKey, comment: String) {
        var comment = unsafe TernBuffer()
        let raw = try unsafe object { error in unsafe Data(text.utf8).withSlice { unsafe tern_key_parse($0, &comment, error) } }
        return unsafe (SigningKey(raw: raw), comment.take { unsafe String(decoding: $0, as: UTF8.self) })
    }

    /// A key whose private half stays elsewhere. `sign` gets the message and returns the raw
    /// signature; it runs on a thread that it may block for as long as Face ID takes.
    static func external(publicBlob: Data, sign: @escaping @Sendable (Data) throws -> Data) throws -> SigningKey {
        let signer = ExternalSigner(sign)
        let raw = try unsafe object { error in
            unsafe publicBlob.withSlice { unsafe tern_key_external($0, signer.makeTernSigner(), error) }
        }
        return unsafe SigningKey(raw: raw, signer: signer)
    }

    /// What to store in the Keychain so that `load` can bring a software key back.
    var secret: Data { unsafe handle.use { unsafe tern_key_secret($0).take(Data.init(buffer:)) } }

    /// Why an external key couldn't sign, such as a cancelled Face ID prompt.
    var signingFailure: (any Error)? { signer?.failure.withLock { $0 } }

    private static func object(_ make: (UnsafeMutablePointer<OpaquePointer?>) -> OpaquePointer?) throws -> OpaquePointer {
        var error: OpaquePointer?
        if let object = unsafe make(&error) { return unsafe object }
        throw KeyImportError.explaining(RustError(unsafe OwnedError(owning: error)))
    }
}

/// Signs for Rust, off the cooperative pool: Face ID can block its thread for a long time.
nonisolated private final class ExternalSigner: Sendable {
    let failure = Mutex<(any Error)?>(nil)
    private let sign: @Sendable (Data) throws -> Data

    init(_ sign: @escaping @Sendable (Data) throws -> Data) { self.sign = sign }

    private func answer(_ reply: OpaquePointer?, to message: Data) {
        nonisolated(unsafe) let reply = unsafe reply
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let signature: Data
            do {
                signature = try sign(message)
            } catch {
                failure.withLock { $0 = error }
                signature = Data()
            }
            unsafe signature.withSlice { unsafe tern_sign_finish(reply, $0) }
        }
    }

    func makeTernSigner() -> TernSigner {
        unsafe TernSigner(object: TernObject(retaining: self), vtable: Self.vtable.pointer)
    }

    private static let vtable = unsafe VTable(TernSignerVTable(
        sign: { ctx, message, reply in
            unsafe Unmanaged<ExternalSigner>.fromOpaque(ctx!).takeUnretainedValue().answer(reply, to: message.copy)
        },
        release: { unsafe TernObject.release($0) }
    ))
}

extension KeyKind {
    nonisolated fileprivate init(_ kind: TernKeyKind) {
        self = switch kind {
        case TernKeyKind_EcdsaP384: .ecdsaP384
        case TernKeyKind_EcdsaP521: .ecdsaP521
        case TernKeyKind_MlDsa65: .secureEnclaveMLDSA65
        case TernKeyKind_MlDsa87: .secureEnclaveMLDSA87
        default: .rsa
        }
    }

    nonisolated fileprivate var ternKind: TernKeyKind {
        switch self {
        case .ecdsaP384: TernKeyKind_EcdsaP384
        case .ecdsaP521: TernKeyKind_EcdsaP521
        case .rsa: TernKeyKind_Rsa
        case .secureEnclaveMLDSA65: TernKeyKind_MlDsa65
        case .secureEnclaveMLDSA87: TernKeyKind_MlDsa87
        }
    }
}
