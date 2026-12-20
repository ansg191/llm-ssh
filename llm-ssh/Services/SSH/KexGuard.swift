import Foundation
import NIOCore

/// Which session key exchanges Tern accepts, and how swift-nio-ssh will pick one.
///
/// swift-nio-ssh's algorithm list is fixed. Under RFC 4253 §7.1 the client's first algorithm that
/// the server also supports wins, so by reading the server's KEXINIT we know exactly what will be
/// negotiated and can refuse before the exchange starts.
nonisolated enum KexPolicy {
    /// swift-nio-ssh 0.15's client offer, in order (SSHKeyExchangeStateMachine.supportedKeyExchangeAlgorithms).
    static let clientOffer = [
        "ecdh-sha2-nistp384",
        "ecdh-sha2-nistp256",
        "ecdh-sha2-nistp521",
        "curve25519-sha256",
        "curve25519-sha256@libssh.org",
    ]

    /// No 256-bit curves: only P-384 and P-521 ECDH (post-quantum hybrids once the library has them).
    static let allowed: Set<String> = ["ecdh-sha2-nistp384", "ecdh-sha2-nistp521"]

    /// What the handshake will negotiate against this server list, or nil if nothing matches.
    static func negotiated(serverOffer: [String]) -> String? {
        clientOffer.first { serverOffer.contains($0) }
    }

    static func check(serverOffer: [String]) throws -> String {
        guard let algorithm = negotiated(serverOffer: serverOffer) else {
            throw SSHClientError.noCommonKeyExchange(serverOffer)
        }
        guard allowed.contains(algorithm) else {
            throw SSHClientError.weakKeyExchange(algorithm)
        }
        return algorithm
    }

    static func displayName(_ algorithm: String) -> String {
        switch algorithm {
        case "ecdh-sha2-nistp384": "ECDH P-384"
        case "ecdh-sha2-nistp521": "ECDH P-521"
        default: algorithm
        }
    }
}

/// Reads the server's identification line and first binary packet (its KEXINIT, sent in the clear).
nonisolated struct ServerHelloParser {
    struct Result: Equatable {
        var banner: String
        var keyExchangeAlgorithms: [String]
        var hostKeyAlgorithms: [String]
    }

    /// Generous ceiling: a KEXINIT is normally ~1-2 KB. Stops a hostile server filling memory.
    static let maximumBytes = 64 * 1024

    enum Outcome: Equatable {
        case needMoreData
        case parsed(Result)
    }

    static func parse(_ bytes: [UInt8]) throws -> Outcome {
        guard bytes.count <= maximumBytes else { throw SSHClientError.malformedServerHello }
        // RFC 4253 §4.2: the server may send other lines before "SSH-".
        var offset = 0
        var banner: String?
        while banner == nil {
            guard let newline = bytes[offset...].firstIndex(of: 0x0A) else { return .needMoreData }
            var line = bytes[offset..<newline]
            if line.last == 0x0D { line = line.dropLast() }
            offset = newline + 1
            let text = String(decoding: line, as: UTF8.self)
            if text.hasPrefix("SSH-") {
                guard text.hasPrefix("SSH-2.0-") || text.hasPrefix("SSH-1.99-") else {
                    throw SSHClientError.unsupportedProtocol(text)
                }
                banner = text
            }
        }

        // Binary packet: uint32 packet_length, byte padding_length, payload, padding.
        guard bytes.count >= offset + 5 else { return .needMoreData }
        let packetLength = Int(bytes[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard packetLength >= 2, packetLength <= maximumBytes else { throw SSHClientError.malformedServerHello }
        guard bytes.count >= offset + 4 + packetLength else { return .needMoreData }
        let paddingLength = Int(bytes[offset + 4])
        guard paddingLength < packetLength - 1 else { throw SSHClientError.malformedServerHello }
        let payload = Array(bytes[(offset + 5)..<(offset + 4 + packetLength - paddingLength)])

        // SSH_MSG_KEXINIT (20), 16-byte cookie, then name-lists.
        guard payload.first == 20, payload.count > 17 else { throw SSHClientError.malformedServerHello }
        var cursor = 17
        func nameList() throws -> [String] {
            guard payload.count >= cursor + 4 else { throw SSHClientError.malformedServerHello }
            let length = Int(payload[cursor..<cursor + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            cursor += 4
            guard payload.count >= cursor + length else { throw SSHClientError.malformedServerHello }
            defer { cursor += length }
            let text = String(decoding: payload[cursor..<cursor + length], as: UTF8.self)
            return text.split(separator: ",").map(String.init)
        }
        let kex = try nameList()
        let hostKeys = try nameList()
        return .parsed(Result(banner: banner!, keyExchangeAlgorithms: kex, hostKeyAlgorithms: hostKeys))
    }
}

/// Sits in front of NIOSSHHandler and holds back every byte from the server until its KEXINIT
/// passes KexPolicy. Then it replays the bytes and removes itself; otherwise it closes the connection
/// before swift-nio-ssh sees the server's offer.
///
/// The KEXINIT checked here is the one the handshake uses, and it is covered by the exchange hash the
/// server's host key signs, so it can't be swapped in transit without the handshake failing.
nonisolated final class KexGuardHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private var buffered: [UInt8] = []
    private var done = false
    private let onDecision: (Result<(algorithm: String, banner: String), Error>) -> Void

    init(onDecision: @escaping (Result<(algorithm: String, banner: String), Error>) -> Void) {
        self.onDecision = onDecision
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !done else {
            context.fireChannelRead(data)
            return
        }
        var buffer = unwrapInboundIn(data)
        buffered += buffer.readBytes(length: buffer.readableBytes) ?? []
        do {
            switch try ServerHelloParser.parse(buffered) {
            case .needMoreData:
                return
            case .parsed(let hello):
                let algorithm = try KexPolicy.check(serverOffer: hello.keyExchangeAlgorithms)
                done = true
                onDecision(.success((algorithm, hello.banner)))
                var replay = context.channel.allocator.buffer(capacity: buffered.count)
                replay.writeBytes(buffered)
                buffered = []
                context.fireChannelRead(wrapInboundOut(replay))
                context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            }
        } catch {
            done = true
            buffered = []
            onDecision(.failure(error))
            context.close(promise: nil)
        }
    }
}
