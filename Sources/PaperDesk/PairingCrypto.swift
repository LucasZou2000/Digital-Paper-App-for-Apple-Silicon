import CommonCrypto
import CryptoKit
import Foundation
import Security

enum PairingError: LocalizedError {
    case message, proof, pin, certificate, cryptography, outOfSequence

    var errorDescription: String? {
        switch self {
        case .message: return "电子纸返回的配对数据格式异常。请确认设备型号和连接地址。"
        case .proof: return "配对校验失败。请检查电子纸连接并重新配对。"
        case .pin: return "配对码未通过验证。请重新请求电子纸上的配对码。"
        case .certificate: return "电子纸返回了无效的证书。"
        case .cryptography: return "无法完成密钥计算或签名。"
        case .outOfSequence: return "配对会话已失效，请重新配对。"
        }
    }
}

/// Only the credentials issued for this installation. Persist these together in Keychain.
struct PaperIdentity: Codable, Sendable {
    let clientID: String
    let privateKey: Data  // PKCS#1 DER
    let certificate: Data // Device X.509 DER

    func signature(for nonce: String) throws -> String {
        let options: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        guard !nonce.isEmpty,
              let key = SecKeyCreateWithData(privateKey as CFData, options as CFDictionary, nil),
              let result = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                                  Data(nonce.utf8) as CFData, nil) else {
            throw PairingError.cryptography
        }
        return (result as Data).base64EncodedString()
    }

    static func generate(certificate bytes: Data) throws -> (identity: PaperIdentity, publicPEM: Data) {
        let certificate = try normalizedCertificate(bytes)
        let options: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        guard let key = SecKeyCreateRandomKey(options as CFDictionary, nil),
              let publicKey = SecKeyCopyPublicKey(key),
              let secret = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let exported = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw PairingError.cryptography
        }
        let identity = PaperIdentity(clientID: UUID().uuidString.lowercased(), privateKey: secret,
                                     certificate: certificate)

        // Security exports an RSAPublicKey. The reader expects a SubjectPublicKeyInfo PEM.
        // Both the bit string and the sequence have two-byte DER lengths for RSA-2048.
        func field(_ type: UInt8, _ value: Data) -> Data {
            Data([type, 0x82, UInt8(value.count >> 8), UInt8(truncatingIfNeeded: value.count)]) + value
        }
        let rsaOID = Data([0x30,0x0d,0x06,0x09,0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x01,0x05,0x00])
        let keyInfo = field(0x30, rsaOID + field(0x03, Data([0]) + exported))
        let body = keyInfo.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return (identity, Data("-----BEGIN PUBLIC KEY-----\n\(body)\n-----END PUBLIC KEY-----".utf8))
    }

    private static func normalizedCertificate(_ input: Data) throws -> Data {
        var der = input
        if let text = String(data: input, encoding: .utf8),
           let start = text.range(of: "-----BEGIN CERTIFICATE-----"),
           let end = text.range(of: "-----END CERTIFICATE-----", range: start.upperBound..<text.endIndex),
           let parsed = Data(base64Encoded: text[start.upperBound..<end.lowerBound].filter { !$0.isWhitespace }) {
            der = parsed
        }
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else {
            throw PairingError.certificate
        }
        return SecCertificateCopyData(cert) as Data
    }
}

/// Transient keys for one PIN session only. The DPT packet format dictates these algorithms.
struct PairingKeys: Sendable {
    private let authentication: SymmetricKey
    private let encryption: Data

    static func random(_ size: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: size)
        guard SecRandomCopyBytes(kSecRandomDefault, size, &bytes) == errSecSuccess else {
            throw PairingError.cryptography
        }
        return Data(bytes)
    }

    init(sharedSecret: Data, salt: Data) throws {
        var bytes = [UInt8](repeating: 0, count: 48)
        let status = sharedSecret.withUnsafeBytes { password in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                    password.bindMemory(to: Int8.self).baseAddress, password.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress, saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 10_000, &bytes, 48)
            }
        }
        guard status == kCCSuccess else { throw PairingError.cryptography }
        authentication = SymmetricKey(data: Data(bytes.prefix(32)))
        encryption = Data(bytes.suffix(16))
    }

    func tag(_ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: authentication))
    }

    func matches(_ proof: Data, _ message: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message, using: authentication)
    }

    func wrap(_ bytes: Data) throws -> Data {
        let iv = try Self.random(kCCBlockSizeAES128)
        return try crypt(CCOperation(kCCEncrypt), bytes + tag(bytes).prefix(8), iv) + iv
    }

    func unwrap(_ packet: Data) throws -> Data {
        let block = kCCBlockSizeAES128
        guard packet.count >= 2 * block, packet.count.isMultiple(of: block) else {
            throw PairingError.message
        }
        let clear = try crypt(CCOperation(kCCDecrypt), packet.dropLast(block), packet.suffix(block))
        guard clear.count >= 8 else { throw PairingError.proof }
        let bytes = clear.dropLast(8)
        var difference: UInt8 = 0
        for (a, b) in zip(tag(bytes).prefix(8), clear.suffix(8)) { difference |= a ^ b }
        guard difference == 0 else { throw PairingError.proof }
        return bytes
    }

    private func crypt(_ operation: CCOperation, _ input: Data, _ iv: Data) throws -> Data {
        let capacity = input.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: capacity)
        var length = 0
        let status = encryption.withUnsafeBytes { key in
            iv.withUnsafeBytes { vector in
                input.withUnsafeBytes { data in
                    CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            key.baseAddress, key.count, vector.baseAddress,
                            data.baseAddress, data.count, &output, capacity, &length)
                }
            }
        }
        guard status == kCCSuccess else { throw PairingError.cryptography }
        return Data(output.prefix(length))
    }
}
