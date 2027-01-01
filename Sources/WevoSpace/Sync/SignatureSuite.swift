import Crypto
import Foundation

/// The layout of the signed messages of a propose, named by its `signatureVersion`.
enum MessageLayout: Int {
    /// `SignedMessageV1`, for `p256-v1` only.
    case v1 = 1
    /// `SignedMessageV2`, which every later suite shares.
    case v2 = 2
}

/// The signature algorithm family of a public key (see Decision 0006).
enum SignatureSuite: String, CaseIterable {
    case p256V1 = "p256-v1"
    case mldsa65V1 = "mldsa65-v1"

    /// Derives the suite from a public key, or returns nil if the key belongs to no known suite.
    /// A key without `kty`/`crv` tags is `p256-v1`; a tag that is present must name P-256.
    /// `mldsa65-v1` is recognized by its `kty` and `alg`.
    /// This only selects the suite. It does not validate the key.
    init?(publicKey: String) {
        struct Tags: Decodable {
            let kty: String?
            let crv: String?
            let alg: String?

            enum CodingKeys: CodingKey { case kty, crv, alg }

            // Unlike the synthesized decoding, an explicit null is not treated as a missing member.
            init(from decoder: any Decoder) throws {
                let members = try decoder.container(keyedBy: CodingKeys.self)
                kty = members.contains(.kty) ? try members.decode(String.self, forKey: .kty) : nil
                crv = members.contains(.crv) ? try members.decode(String.self, forKey: .crv) : nil
                // Only read for AKP: nothing about a P-256 key may start to depend on it.
                alg = kty == "AKP" ? try members.decode(String.self, forKey: .alg) : nil
            }
        }
        guard let tags = try? JSONDecoder().decode(Tags.self, from: Data(publicKey.utf8)) else { return nil }

        switch (tags.kty, tags.crv, tags.alg) {
        case (nil, nil, _), ("EC", nil, _), (nil, "P-256", _), ("EC", "P-256", _):
            self = .p256V1
        case ("AKP", nil, "ML-DSA-65"):
            self = .mldsa65V1
        default:
            return nil
        }
    }

    /// The message layout that the suite signs. A layout does not tell the suite: only a key does.
    var layout: MessageLayout {
        switch self {
        case .p256V1: .v1
        case .mldsa65V1: .v2
        }
    }

    /// The algorithm of the suite's keys, as error messages name it.
    var keyAlgorithm: String {
        switch self {
        case .p256V1: "P-256"
        case .mldsa65V1: "ML-DSA-65"
        }
    }

    /// The algorithms a key of the v2 layout can have, as the refusal of a creator key names them.
    static var v2KeyAlgorithms: String {
        allCases.filter { $0.layout == .v2 }.map(\.keyAlgorithm).joined(separator: " or ")
    }

    /// The bytes that the v2 layout signs for `publicKey`, or nil if it is not a key of this suite
    /// in its one accepted spelling. Always nil for `p256-v1`, which does not sign that layout.
    func v2PublicKey(from publicKey: String) -> Data? {
        switch self {
        case .p256V1: nil
        case .mldsa65V1: MLDSA65JWK(publicKey)?.rawRepresentation
        }
    }

    var verifier: any SignatureVerifier {
        switch self {
        case .p256V1: P256SignatureVerifier()
        case .mldsa65V1: MLDSA65SignatureVerifier()
        }
    }

    /// Whether a new propose may use `publicKey` with this suite. For `p256-v1` this is stricter
    /// than verification, which also takes the untagged keys of stored records.
    func isValidForNewPropose(publicKey: String) -> Bool {
        switch self {
        case .p256V1: Self.isTaggedP256Key(publicKey)
        case .mldsa65V1: MLDSA65JWK(publicKey) != nil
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

/// A public key of `mldsa65-v1`. Exactly one spelling of each key is accepted, so that one key
/// can never appear as two identities.
struct MLDSA65JWK {
    /// The FIPS 204 public key.
    let rawRepresentation: Data

    init?(_ jwk: String) {
        struct Fields: Decodable {
            let pub: String
        }
        guard let fields = try? JSONDecoder().decode(Fields.self, from: Data(jwk.utf8)),
              let raw = Data(base64URLEncoded: fields.pub), raw.count == 1952 else {
            return nil
        }
        // Compared as bytes: `==` on strings also matches characters that are only canonically
        // equivalent, such as the Kelvin sign for "K".
        guard jwk.utf8.elementsEqual(Self.encode(raw).utf8) else { return nil }
        rawRepresentation = raw
    }

    static func encode(_ rawRepresentation: Data) -> String {
        #"{"alg":"ML-DSA-65","kty":"AKP","pub":"\#(rawRepresentation.base64URLEncodedString())"}"#
    }
}
