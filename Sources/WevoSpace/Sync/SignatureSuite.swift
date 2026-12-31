import Crypto
import Foundation

/// The signature algorithm family of a public key (see Decision 0006).
enum SignatureSuite: String {
    case p256V1 = "p256-v1"

    /// Derives the suite from a public key, or returns nil if the key belongs to no known suite.
    /// A key without `kty`/`crv` tags is `p256-v1`; a tag that is present must name P-256.
    /// This only selects the suite. It does not validate the key.
    init?(publicKey: String) {
        struct Tags: Decodable {
            let kty: String?
            let crv: String?

            enum CodingKeys: CodingKey { case kty, crv }

            // Unlike the synthesized decoding, an explicit null is not treated as a missing member.
            init(from decoder: any Decoder) throws {
                let members = try decoder.container(keyedBy: CodingKeys.self)
                kty = members.contains(.kty) ? try members.decode(String.self, forKey: .kty) : nil
                crv = members.contains(.crv) ? try members.decode(String.self, forKey: .crv) : nil
            }
        }
        guard let tags = try? JSONDecoder().decode(Tags.self, from: Data(publicKey.utf8)),
              tags.kty == nil || tags.kty == "EC",
              tags.crv == nil || tags.crv == "P-256" else {
            return nil
        }
        self = .p256V1
    }

    var verifier: any SignatureVerifier {
        switch self {
        case .p256V1: P256SignatureVerifier()
        }
    }

    /// Whether a new propose may use `publicKey` with this suite. For `p256-v1` this is stricter
    /// than verification, which also takes the untagged keys of stored records.
    func isValidForNewPropose(publicKey: String) -> Bool {
        switch self {
        case .p256V1: Self.isTaggedP256Key(publicKey)
        }
    }

    /// `kty` "EC", `crv` "P-256", and 32-byte base64url `x`/`y` coordinates that make up a valid
    /// public key.
    private static func isTaggedP256Key(_ key: String) -> Bool {
        struct Fields: Decodable {
            let kty: String
            let crv: String
            let x: String
            let y: String
        }
        guard let jwk = try? JSONDecoder().decode(Fields.self, from: Data(key.utf8)),
              jwk.kty == "EC", jwk.crv == "P-256",
              let x = Data(base64URLEncoded: jwk.x), x.count == 32,
              let y = Data(base64URLEncoded: jwk.y), y.count == 32 else {
            return false
        }
        // Only the X9.63 initializer checks the point on every platform (CryptoKit's raw one does not).
        return (try? P256.Signing.PublicKey(x963Representation: Data([0x04]) + x + y)) != nil
    }
}
