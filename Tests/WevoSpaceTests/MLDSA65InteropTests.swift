import Crypto
import Foundation
import Testing

/// Checks that a signature made by CryptoKit on an Apple device verifies here. On Linux this
/// exercises swift-crypto's BoringSSL implementation, which is what the deployed server runs.
/// On Apple platforms `Crypto` re-exports CryptoKit, so a macOS pass does not prove interop.
@Suite("ML-DSA-65 interop with CryptoKit")
struct MLDSA65InteropTests {
    @available(macOS 26, *)
    private func isValid(signature: Data, message: String) throws -> Bool {
        let key = try MLDSA65.PublicKey(rawRepresentation: MLDSA65CryptoKitVector.publicKey)
        return key.isValidSignature(signature, for: Data(message.utf8))
    }

    @Test("Accepts a CryptoKit signature")
    @available(macOS 26, *)
    func acceptsCryptoKitSignature() throws {
        #expect(try isValid(signature: MLDSA65CryptoKitVector.signature,
                            message: MLDSA65CryptoKitVector.message))
    }

    @Test("Rejects a changed message")
    @available(macOS 26, *)
    func rejectsChangedMessage() throws {
        #expect(try !isValid(signature: MLDSA65CryptoKitVector.signature,
                             message: MLDSA65CryptoKitVector.message + "!"))
    }

    @Test("Rejects a changed signature")
    @available(macOS 26, *)
    func rejectsChangedSignature() throws {
        var signature = MLDSA65CryptoKitVector.signature
        signature[signature.startIndex] ^= 0x01
        #expect(try !isValid(signature: signature, message: MLDSA65CryptoKitVector.message))
    }
}
