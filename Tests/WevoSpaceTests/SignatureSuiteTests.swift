@testable import WevoSpace
import Foundation
import Testing

@Suite("Signature Suite Tests")
struct SignatureSuiteTests {

    static let unknownKeys = [
        #"{"alg":"ML-DSA-44","kty":"AKP","pub":"AAAA"}"#,
        #"{"alg":null,"kty":"AKP","pub":"AAAA"}"#,
        #"{"kty":"AKP","pub":"AAAA"}"#,
        #"{"alg":"ML-DSA-65","kty":"OKP","pub":"AAAA"}"#,
        #"{"alg":"ML-DSA-65","crv":"P-256","kty":"AKP","pub":"AAAA"}"#,
        #"{"crv":"Ed25519","kty":"OKP","x":"AAAA"}"#,
        #"{"crv":"P-384","kty":"EC","x":"AAAA","y":"AAAA"}"#,
        #"{"kty":"RSA","n":"AAAA","e":"AQAB"}"#,
        #"{"kty":1,"x":"AAAA","y":"AAAA"}"#,
        #"{"crv":"P-256","kty":null,"x":"AAAA","y":"AAAA"}"#,
        #"{"crv":null,"kty":"EC","x":"AAAA","y":"AAAA"}"#,
        "not-a-key",
        "[]",
        "",
    ]

    // An `alg` member has never mattered for a P-256 key and still must not.
    @Test("P-256 keys, tagged or not, are p256-v1", arguments: [
        PublicKeySamples.creator,
        P256Participant(tagged: false).publicKey,
        PublicKeySamples.creator.replacingOccurrences(of: "{", with: #"{"alg":1,"#),
    ])
    func p256Keys(key: String) {
        #expect(SignatureSuite(publicKey: key) == .p256V1)
        #expect(SignatureSuite.p256V1.rawValue == "p256-v1")
    }

    @Test("Other keys have no suite", arguments: unknownKeys)
    func unknownKeyHasNoSuite(key: String) {
        #expect(SignatureSuite(publicKey: key) == nil)
    }

    // A suite added later signs the v2 layout (Decision 0006), so only p256-v1 signs v1.
    @Test("Only p256-v1 signs the v1 layout")
    func layouts() {
        #expect(SignatureSuite.allCases.filter { $0.layout == .v1 } == [.p256V1])
        #expect(MessageLayout(rawValue: 1) == .v1)
        #expect(MessageLayout(rawValue: 2) == .v2)
        #expect(MessageLayout(rawValue: 3) == nil)
    }

    @Test("A valid P-256 signature is not accepted under another key type")
    func relabelledKeyIsRejected() throws {
        let signer = P256Participant()
        let signature = try signer.sign("message")
        let verifier = SuiteSignatureVerifier()
        let relabelled = signer.publicKey.replacingOccurrences(of: "P-256", with: "P-384")

        #expect(verifier.verify(signature: signature, message: Data("message".utf8), publicKey: signer.publicKey))
        #expect(!verifier.verify(signature: signature, message: Data("message".utf8), publicKey: relabelled))
    }
}
