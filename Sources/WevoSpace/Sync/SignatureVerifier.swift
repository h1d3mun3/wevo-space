import Crypto
import Foundation

protocol SignatureVerifier: Sendable {
    func verify(signature: String, message: Data, publicKey: String) -> Bool
}

/// Verifies with the suite of the public key, and rejects a key that belongs to no known suite.
struct SuiteSignatureVerifier: SignatureVerifier {
    func verify(signature: String, message: Data, publicKey: String) -> Bool {
        guard let suite = SignatureSuite(publicKey: publicKey) else { return false }
        return suite.verifier.verify(signature: signature, message: message, publicKey: publicKey)
    }
}

struct P256SignatureVerifier: SignatureVerifier {
    func verify(signature: String, message: Data, publicKey: String) -> Bool {
        guard let jsonData = publicKey.data(using: .utf8),
              let jwk = try? JSONDecoder().decode(JWKPublicKey.self, from: jsonData),
              let xData = Data(base64URLEncoded: jwk.x),
              let yData = Data(base64URLEncoded: jwk.y) else { return false }

        var x963 = Data([0x04])
        x963.append(contentsOf: xData)
        x963.append(contentsOf: yData)

        guard let sigData = Data(base64Encoded: signature),
              let key = try? P256.Signing.PublicKey(x963Representation: x963),
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: sigData) else { return false }

        return key.isValidSignature(sig, for: message)
    }
}

/// Pure ML-DSA-65 with an empty context string.
struct MLDSA65SignatureVerifier: SignatureVerifier {
    func verify(signature: String, message: Data, publicKey: String) -> Bool {
        guard let jwk = MLDSA65JWK(publicKey),
              let signatureData = Data(base64Encoded: signature), signatureData.count == 3309,
              let key = try? MLDSA65.PublicKey(rawRepresentation: jwk.rawRepresentation) else { return false }
        return key.isValidSignature(signatureData, for: message)
    }
}

struct JWKPublicKey: Decodable {
    let x: String
    let y: String
}

extension Data {
    init?(base64URLEncoded string: String) {
        var s = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = s.count % 4
        if remainder > 0 { s += String(repeating: "=", count: 4 - remainder) }
        self.init(base64Encoded: s)
    }

    /// Without padding.
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
