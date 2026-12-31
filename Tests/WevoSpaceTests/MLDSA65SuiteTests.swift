@testable import WevoSpace
import Crypto
import Foundation
import Testing

/// An ML-DSA-65 participant for tests.
struct MLDSA65Participant {
    let privateKey = try! MLDSA65.PrivateKey()
    var rawPublicKey: Data { privateKey.publicKey.rawRepresentation }
    var publicKey: String { MLDSA65JWK.encode(rawPublicKey) }

    func sign(_ message: Data) throws -> String {
        try privateKey.signature(for: message).base64EncodedString()
    }
}

@Suite("mldsa65-v1 Suite Tests")
struct MLDSA65SuiteTests {
    private static let raw = MLDSA65CryptoKitVector.publicKey
    private static let pub = raw.base64URLEncodedString()
    private static let canonical = #"{"alg":"ML-DSA-65","kty":"AKP","pub":"\#(pub)"}"#

    /// Other spellings of the same key, and keys that are not valid at all.
    private static let rejectedKeys = [
        #"{"kty":"AKP","alg":"ML-DSA-65","pub":"\#(pub)"}"#,  // another order
        #"{"alg": "ML-DSA-65","kty":"AKP","pub":"\#(pub)"}"#,
        canonical + "\n",
        " " + canonical,
        #"{"alg":"ML-DSA-65","kid":"1","kty":"AKP","pub":"\#(pub)"}"#,
        #"{"alg":"ML-DSA-65","kty":"AKP","priv":"AAAA","pub":"\#(pub)"}"#,
        #"{"alg":"ML-DSA-65","alg":"ML-DSA-65","kty":"AKP","pub":"\#(pub)"}"#,
        #"{"alg":"ML-DSA-65","kty":"\u0041KP","pub":"\#(pub)"}"#,  // a JSON escape
        #"{"alg":"ML-DSA-65","kty":"A"# + "\u{212A}" + #"P","pub":"\#(pub)"}"#,  // Kelvin sign, "K" to String ==
        #"{"alg":"ML-DSA-65","kty":"AKP","pub":"\#(pub)="}"#,
        MLDSA65JWK.encode(raw).replacingOccurrences(of: "-DSA-", with: "_DSA_"),
        canonical.replacingOccurrences(of: pub, with: raw.base64EncodedString()),
        canonical.replacingOccurrences(of: pub, with: pub.dropLast() + "1"),  // unused bits set
        MLDSA65JWK.encode(raw.dropLast()),
        MLDSA65JWK.encode(raw + [0]),
        #"{"alg":"ML-DSA-65","kty":"AKP"}"#,
        #"{"alg":"ML-DSA-65","kty":"AKP","pub":""}"#,
        "",
    ]

    @Test("An ML-DSA-65 key is mldsa65-v1")
    func suite() {
        #expect(SignatureSuite(publicKey: Self.canonical) == .mldsa65V1)
        #expect(SignatureSuite.mldsa65V1.rawValue == "mldsa65-v1")
    }

    @Test("The canonical spelling is accepted")
    func canonicalKey() {
        #expect(Self.pub.count == 2603)
        #expect(MLDSA65JWK.encode(Self.raw) == Self.canonical)
        #expect(MLDSA65JWK(Self.canonical)?.rawRepresentation == Self.raw)
        #expect(SignatureSuite.mldsa65V1.isValidForNewPropose(publicKey: Self.canonical))
        #expect(!SignatureSuite.p256V1.isValidForNewPropose(publicKey: Self.canonical))
        #expect(!SignatureSuite.mldsa65V1.isValidForNewPropose(publicKey: PublicKeySamples.creator))
    }

    @Test("Every other spelling is rejected, also when verifying", arguments: rejectedKeys)
    func otherSpellings(key: String) {
        #expect(MLDSA65JWK(key) == nil)
        #expect(!MLDSA65SignatureVerifier().verify(
            signature: MLDSA65CryptoKitVector.signature.base64EncodedString(),
            message: Data(MLDSA65CryptoKitVector.message.utf8),
            publicKey: key
        ))
    }

    @Test("Verification is dispatched to ML-DSA-65")
    func verification() throws {
        let verifier = SuiteSignatureVerifier()
        let message = Data(MLDSA65CryptoKitVector.message.utf8)
        let raw = MLDSA65CryptoKitVector.signature
        let signature = raw.base64EncodedString()
        func verify(_ signature: String, _ message: Data, _ key: String = Self.canonical) -> Bool {
            verifier.verify(signature: signature, message: message, publicKey: key)
        }

        #expect(verify(signature, message))
        #expect(!verify(signature, message + [0]))
        #expect(!verify(signature, message, MLDSA65Participant().publicKey))
        #expect(!verify(signature + "\n", message))
        #expect(!verify(raw.base64URLEncodedString(), message))
        #expect(!verify((raw + [0]).base64EncodedString(), message))
        #expect(!verify(raw.dropLast().base64EncodedString(), message))
        #expect(!verify("", message))
    }

    @Test("A signature with a context string is rejected")
    func contextString() throws {
        let signer = MLDSA65Participant()
        let message = Data("message".utf8)
        let signature = try signer.privateKey.signature(for: message, context: Data("wevo".utf8))
        let verifier = MLDSA65SignatureVerifier()

        #expect(verifier.verify(signature: try signer.sign(message), message: message, publicKey: signer.publicKey))
        #expect(!verifier.verify(signature: signature.base64EncodedString(), message: message, publicKey: signer.publicKey))
    }
}
