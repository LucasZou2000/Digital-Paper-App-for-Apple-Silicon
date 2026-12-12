import BigInt
import Foundation

/// A single DPT registration, ending before the caller sends the final registration packet.
/// Wire format reference: janten/dpt-rp1-py, register() (MIT, see third-party notices).
struct PairingExchange: Sendable {
    private enum Phase: Sendable {
        case awaitingHash(Data)
        case awaitingPIN(deviceHash: Data, transcript: Data)
        case awaitingCertificate(deviceHash: Data, pinKey: Data, transcript: Data)
        case consumed
    }

    let hashRequest: [String: String]
    private let deviceNonce, clientNonce, devicePublic, clientPublic: Data
    private let keys: PairingKeys
    private var phase: Phase

    init(pinReply: [String: String]) throws {
        let n1 = try pinReply.bytes("a", length: 16)
        let address = try pinReply.bytes("b")
        // Keep the Java integer's optional leading sign byte in every transcript MAC.
        let peer = try pinReply.bytes("c")
        guard address.count <= 64, peer.count <= 256 || (peer.count == 257 && peer.first == 0) else {
            throw PairingError.message
        }
        let value = BigUInt(peer)
        let p = Self.modulus
        guard value > 1, value < p - 1, value.power((p - 1) / 2, modulus: p) == 1 else {
            throw PairingError.proof
        }

        let secret = BigUInt(try PairingKeys.random(32)) + 2
        let local = Data([0]) + Self.padded(BigUInt(2).power(secret, modulus: p))
        let shared = Self.padded(value.power(secret, modulus: p))
        let n2 = try PairingKeys.random(16)
        let session = try PairingKeys(sharedSecret: shared, salt: n1 + address + n2)
        let message = n1 + n2 + address + local
        let tag = session.tag(n1 + address + peer + message)
        hashRequest = ["a": n1, "b": n2, "c": address, "d": local, "e": tag].encoded
        deviceNonce = n1
        clientNonce = n2
        devicePublic = peer
        clientPublic = local
        keys = session
        phase = .awaitingHash(message + tag)
    }

    mutating func validate(hashReply: [String: String]) throws {
        guard case let .awaitingHash(previous) = phase else { throw PairingError.outOfSequence }
        phase = .consumed
        let commitment = try hashReply.bytes("b", length: 32)
        let tag = try hashReply.bytes("e", length: 32)
        let message = clientNonce + commitment
        guard try hashReply.bytes("a") == clientNonce, keys.matches(tag, previous + message) else {
            throw PairingError.proof
        }
        phase = .awaitingPIN(deviceHash: commitment, transcript: message + tag)
    }

    mutating func certificateRequest(pin: String) throws -> [String: String] {
        guard case let .awaitingPIN(commitment, previous) = phase else { throw PairingError.outOfSequence }
        guard !pin.isEmpty, pin.utf8.count <= 64 else { throw PairingError.pin }
        let pinKey = keys.tag(Data(pin.utf8))
        let challenge = try PairingKeys.random(16)
        let proof = keys.tag(challenge + pinKey + devicePublic + clientPublic)
        let sealed = try keys.wrap(challenge)
        let message = deviceNonce + proof + sealed
        let tag = keys.tag(previous + message)
        phase = .awaitingCertificate(deviceHash: commitment, pinKey: pinKey, transcript: message + tag)
        return ["a": deviceNonce, "b": proof, "d": sealed, "e": tag].encoded
    }

    mutating func finish(certificateReply: [String: String]) throws -> (identity: PaperIdentity, request: [String: String]) {
        guard case let .awaitingCertificate(commitment, pinKey, previous) = phase else {
            throw PairingError.outOfSequence
        }
        phase = .consumed
        let packet = try certificateReply.bytes("d")
        let tag = try certificateReply.bytes("e", length: 32)
        let message = clientNonce + packet
        guard try certificateReply.bytes("a") == clientNonce, keys.matches(tag, previous + message) else {
            throw PairingError.proof
        }

        let payload = try keys.unwrap(packet)
        guard payload.count > 16,
              keys.matches(commitment, payload.prefix(16) + pinKey + devicePublic + clientPublic) else {
            throw PairingError.pin
        }

        let (identity, publicPEM) = try PaperIdentity.generate(certificate: payload.dropFirst(16))
        let sealed = try keys.wrap(Data(identity.clientID.utf8) + publicPEM)
        let proof = keys.tag(message + tag + deviceNonce + sealed)
        return (identity, ["a": deviceNonce, "d": sealed, "e": proof].encoded)
    }

    private static func padded(_ integer: BigUInt) -> Data {
        let bytes = integer.serialize()
        return Data(repeating: 0, count: 256 - bytes.count) + bytes
    }

    // RFC 3526 §3, MODP group 14, generator 2.
    private static let modulus = BigUInt("""
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1
        29024E088A67CC74020BBEA63B139B22514A08798E3404DD
        EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245
        E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D
        C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F
        83655D23DCA3AD961C62F356208552BB9ED529077096966D
        670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9
        DE2BCBF6955817183995497CEA956AE515D2261898FA0510
        15728E5A8AACAA68FFFFFFFFFFFFFFFF
        """.filter { !$0.isWhitespace }, radix: 16)!
}

private extension Dictionary where Key == String, Value == String {
    func bytes(_ name: String, length: Int? = nil) throws -> Data {
        guard let field = self[name], field.utf8.count <= 65_536,
              let data = Data(base64Encoded: field.filter { !$0.isWhitespace }),
              !data.isEmpty, length == nil || length == data.count else {
            throw PairingError.message
        }
        return data
    }
}

private extension Dictionary where Key == String, Value == Data {
    var encoded: [String: String] { mapValues { $0.base64EncodedString() } }
}
