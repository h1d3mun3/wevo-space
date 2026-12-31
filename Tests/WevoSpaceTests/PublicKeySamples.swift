import Crypto
import Foundation

/// Public key strings shared by the create and sync path tests.
enum PublicKeySamples {
    // Real keys derived from fixed scalars, in the JWK shape the Wevo app produces.
    static let creator = jwk(scalar: 1)
    static let counterparty = jwk(scalar: 2)
    static let other = jwk(scalar: 3)
    static let another = jwk(scalar: 4)

    static let malformed: [String] = {
        let (x, y) = coordinates(scalar: 5)
        let short = base64URL(Data(repeating: 1, count: 31))
        let long = base64URL(Data(repeating: 1, count: 33))
        let zero = base64URL(Data(repeating: 0, count: 32))
        return [
            "",
            "not-a-key",
            "{}",
            json(kty: nil, x: x, y: y),
            json(crv: nil, x: x, y: y),
            json(kty: "RSA", x: x, y: y),
            json(crv: "P-384", x: x, y: y),
            json(x: x, y: nil),
            json(x: "!", y: y),
            json(x: short, y: y),
            json(x: x, y: long),
            json(x: zero, y: zero),  // not a point on the curve
            json(x: x, y: coordinates(scalar: 6).y),  // not a point on the curve
            json(x: x, y: y) + "extra",
        ]
    }()

    /// `key` as a quoted JSON string, for use inside a JSON literal.
    static func jsonString(_ key: String) -> String {
        "\"" + key.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func privateKey(scalar: UInt8) -> P256.Signing.PrivateKey {
        try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + [scalar])
    }

    private static func jwk(scalar: UInt8) -> String {
        let (x, y) = coordinates(scalar: scalar)
        return json(x: x, y: y)
    }

    private static func coordinates(scalar: UInt8) -> (x: String, y: String) {
        let raw = privateKey(scalar: scalar).publicKey.rawRepresentation
        return (base64URL(raw.prefix(32)), base64URL(raw.suffix(32)))
    }

    private static func json(crv: String? = "P-256", kty: String? = "EC", x: String?, y: String?) -> String {
        let fields = [("crv", crv), ("kty", kty), ("x", x), ("y", y)]
        let body = fields.compactMap { name, value in value.map { "\"\(name)\":\"\($0)\"" } }
        return "{" + body.joined(separator: ",") + "}"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
