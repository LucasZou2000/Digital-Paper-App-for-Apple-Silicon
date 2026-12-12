import Foundation
import Security
import Testing
@testable import PaperDesk

struct PairingTests {
    @Test func keyDerivationAndWireFormat() throws {
        // Independently calculated via Python hashlib, HMAC and OpenSSL AES-128-CBC.
        let keys = try PairingKeys(sharedSecret: Data(repeating: 1, count: 256), salt: Data("fakeReader".utf8))
        let payload = Data("PaperDesk".utf8)
        #expect(keys.tag(payload).base64EncodedString() == "j25XwNXmzEgrj/SsKRMWheaZRc+reJn/mKJ2W4/u2DI=")
        var packet = try #require(Data(base64Encoded: "Qt/hk2yvb0AsMHF5mZpzErpZ6MA8PkfsQJZLdMNp9aAAAQIDBAUGBwgJCgsMDQ4P"))
        #expect(try keys.unwrap(packet) == payload)
        packet[packet.count - 1] ^= 1
        #expect(throws: PairingError.proof) { try keys.unwrap(packet) }
        #expect(throws: PairingError.message) { try keys.unwrap(Data()) }
    }

    @Test func invalidPeerKeys() {
        let nonce = Data(repeating: 3, count: 16).base64EncodedString()
        for badValue in ["?", "AA==", "AQ==", Data(repeating: 255, count: 256).base64EncodedString()] {
            #expect(throws: PairingError.self) {
                try PairingExchange(pinReply: ["a": nonce, "b": "AQIDBAUG", "c": badValue])
            }
        }
    }

    @Test func simulatedRegistrationAndAuthentication() throws {
        let n1 = Data(0..<16)
        let mac = Data(0..<6)
        // An artificial exponent of 1 makes the shared secret equal the client's public value.
        // Encode the peer with a leading zero to catch any integer reserialization in the MAC.
        let peer = Data(repeating: 0, count: 256) + Data([2])
        var flow = try PairingExchange(pinReply: encode(["a": n1, "b": mac, "c": peer]))
        let m2 = try decode(flow.hashRequest)
        let n2 = try #require(m2["b"])
        let local = try #require(m2["d"])
        #expect(local.count == 257 && local.first == 0)
        let keys = try PairingKeys(sharedSecret: local.dropFirst(), salt: n1 + mac + n2)
        let hello = n1 + n2 + mac + local
        let helloTag = keys.tag(n1 + mac + peer + hello)
        #expect(m2["e"] == helloTag)

        let pinKey = keys.tag(Data("007125".utf8))
        let challenge = Data(32..<48)
        let hash = keys.tag(challenge + pinKey + peer + local)
        let hashTag = keys.tag(hello + helloTag + n2 + hash)
        var invalid = flow
        #expect(throws: PairingError.proof) {
            try invalid.validate(hashReply: encode(["a": n2, "b": hash, "e": helloTag]))
        }
        try flow.validate(hashReply: encode(["a": n2, "b": hash, "e": hashTag]))
        let m4 = try decode(flow.certificateRequest(pin: "007125"))
        let sealed = try #require(m4["d"])
        let rHash = try keys.tag(keys.unwrap(sealed) + pinKey + peer + local)
        let proof = n1 + rHash + sealed
        let proofTag = keys.tag(n2 + hash + hashTag + proof)
        #expect(m4["b"] == rHash && m4["e"] == proofTag)

        let message = try keys.wrap(challenge + Data(Self.fakeCertificate.utf8))
        let tag = keys.tag(proof + proofTag + n2 + message)
        let m5 = encode(["a": n2, "d": message, "e": tag])
        let (identity, request) = try flow.finish(certificateReply: m5)
        #expect(throws: PairingError.outOfSequence) { try flow.finish(certificateReply: m5) }
        let m6 = try decode(request)
        let box = try #require(m6["d"])
        #expect(m6["e"] == keys.tag(n2 + message + tag + n1 + box))
        let plaintext = try keys.unwrap(box)
        #expect(plaintext.prefix(36) == Data(identity.clientID.utf8))
        let pem = String(decoding: plaintext.dropFirst(36), as: UTF8.self)
        let exported = try #require(Data(base64Encoded: pem.split(separator: "\n").dropFirst().dropLast().joined()))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        let publicKey = try #require(SecKeyCreateWithData(exported as CFData, attributes as CFDictionary, nil))
        let signature = try #require(Data(base64Encoded: identity.signature(for: "nonce")))
        #expect(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                      Data("nonce".utf8) as CFData, signature as CFData, nil))
        #expect(SecCertificateCreateWithData(nil, identity.certificate as CFData) != nil)
    }

    private func encode(_ message: [String: Data]) -> [String: String] {
        message.mapValues { $0.base64EncodedString() }
    }

    private func decode(_ message: [String: String]) throws -> [String: Data] {
        try message.mapValues { try #require(Data(base64Encoded: $0)) }
    }

    // Synthetic self-signed X.509. This checks PEM-to-DER conversion only.
    private static let fakeCertificate = """
    -----BEGIN CERTIFICATE-----
    MIIBITCByAIJAJEUPNn6g/VIMAoGCCqGSM49BAMCMBkxFzAVBgNVBAMMDlBhcGVy
    RGVzay10ZXN0MB4XDTI2MTIxMjAzMDI0MFoXDTI2MTIxMzAzMDI0MFowGTEXMBUG
    A1UEAwwOUGFwZXJEZXNrLXRlc3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQ0
    2DjeP7jbtzyy0wWozcoEBvKthBtWDjumMVkLqIIufdl5y7wtVinqjPFwbcmWnkt0
    2I02Gm/K+ci+6Ltb8hkZMAoGCCqGSM49BAMCA0gAMEUCIQCRcWT9EF3DubrU7HWJ
    4TX+25aeDYVnpzVTjBsdv/hEzQIgabzyQ8FVNJbyoyoDpm2T9pZVs2MEzzzO7j4s
    HM5iK6s=
    -----END CERTIFICATE-----
    """
}
