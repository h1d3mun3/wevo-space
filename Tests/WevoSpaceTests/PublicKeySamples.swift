import Foundation

/// Public key strings shared by the create and sync path tests.
enum PublicKeySamples {
    // Well-formed JWK placeholders, for tests whose verifier does not check signatures.
    static let creator = #"{"x":"AAAA","y":"AAAA"}"#
    static let counterparty = #"{"x":"AAAA","y":"BBBB"}"#
    static let other = #"{"x":"AAAA","y":"CCCC"}"#
    static let another = #"{"x":"AAAA","y":"DDDD"}"#

    static let malformed = [
        "",
        "not-a-key",
        "{}",
        #"{"x":"AAAA"}"#,
        #"{"x":"!","y":"AAAA"}"#,
        #"{"x":"AAAA","y":"AAAA"}extra"#,
    ]

    /// `key` as a quoted JSON string, for use inside a JSON literal.
    static func jsonString(_ key: String) -> String {
        "\"" + key.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
