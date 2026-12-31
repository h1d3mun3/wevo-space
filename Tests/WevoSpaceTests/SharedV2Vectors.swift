@testable import WevoSpace
import Crypto
import Foundation
import Testing

/// The v2 test vectors shared with the client. The file is a byte-for-byte copy of the one in the
/// wevo repository (`WevoTests/TestVectors/signed-message-v2.json`): never edit it here.
struct SharedV2Vectors: Decodable {
    struct Propose: Decodable {
        let name: String
        var signatureVersion: Int
        var proposeId: String
        var contentHash: String
        var creatorPublicKey: String
        var counterpartyPublicKeys: [String]
        var createdAt: String
        let message: String
        let proposalHash: String
        var signature: String

        func messages() throws -> SignedMessageV2 {
            try SignedMessageV2(
                proposeId: try #require(UUID(uuidString: proposeId)), contentHash: contentHash,
                creatorPublicKey: creatorPublicKey, counterpartyPublicKeys: counterpartyPublicKeys, createdAt: createdAt
            )
        }
    }

    struct Transition: Decodable {
        var operation: String
        let propose: String
        var signerPublicKey: String
        var timestamp: String
        let message: String
        var signature: String
    }

    enum Rejection: String, Decodable {
        case input, signature
    }

    struct RejectedPropose: Decodable {
        struct Values: Decodable {
            let signatureVersion: Int?
            let proposeId: String?
            let contentHash: String?
            let creatorPublicKey: String?
            let counterpartyPublicKeys: [String]?
            let createdAt: String?
            let signature: String?
        }
        let name: String
        let rejectedBy: Rejection
        let replace: Values

        func apply(to accepted: Propose) -> Propose {
            var propose = accepted
            if let value = replace.signatureVersion { propose.signatureVersion = value }
            if let value = replace.proposeId { propose.proposeId = value }
            if let value = replace.contentHash { propose.contentHash = value }
            if let value = replace.creatorPublicKey { propose.creatorPublicKey = value }
            if let value = replace.counterpartyPublicKeys { propose.counterpartyPublicKeys = value }
            if let value = replace.createdAt { propose.createdAt = value }
            if let value = replace.signature { propose.signature = value }
            return propose
        }
    }

    struct RejectedTransition: Decodable {
        struct Values: Decodable {
            let operation: String?
            let signerPublicKey: String?
            let timestamp: String?
            let signature: String?
        }
        let name: String
        let rejectedBy: Rejection
        let replace: Values

        func apply(to accepted: Transition) -> Transition {
            var transition = accepted
            if let value = replace.operation { transition.operation = value }
            if let value = replace.signerPublicKey { transition.signerPublicKey = value }
            if let value = replace.timestamp { transition.timestamp = value }
            if let value = replace.signature { transition.signature = value }
            return transition
        }
    }

    struct RejectedTime: Decodable {
        let name: String
        let value: String
        let createdAtSignature: String
        let timestampSignature: String
    }

    let proposes: [Propose]
    let transitions: [Transition]
    let rejectedProposes: [RejectedPropose]
    let rejectedTransitions: [RejectedTransition]
    let rejectedTimes: [RejectedTime]

    static let file: Data = {
        let url = Bundle.module.url(forResource: "signed-message-v2", withExtension: "json", subdirectory: "TestVectors")
        return try! Data(contentsOf: url!)
    }()
    static let shared = try! JSONDecoder().decode(SharedV2Vectors.self, from: file)

    func propose(named name: String) throws -> Propose {
        try #require(proposes.first { $0.name == name })
    }
}

func hex(_ data: some Sequence<UInt8>) -> String {
    data.map { byte in
        let digits = String(byte, radix: 16)
        return digits.count == 1 ? "0" + digits : digits
    }.joined()
}

@Suite("Shared v2 Vector Tests")
struct SharedV2VectorTests {
    private let vectors = SharedV2Vectors.shared
    private let verifier = SuiteSignatureVerifier()

    @Test("The file is the one the client uses")
    func fileHash() {
        #expect(hex(SHA256.hash(data: SharedV2Vectors.file))
            == "4677f7f67914fec2dd26db73d175ea9177e5b8c37bcc11f8e0e6393ce38d32b5")
    }

    @Test("Proposes give the shared bytes, and their signatures verify")
    func proposes() throws {
        #expect(vectors.proposes.count == 2)
        for vector in vectors.proposes {
            let messages = try vector.messages()
            #expect(hex(messages.proposed) == vector.message, "\(vector.name)")
            #expect(hex(messages.proposalHash) == vector.proposalHash, "\(vector.name)")
            #expect(verifier.verify(signature: vector.signature, message: messages.proposed,
                                    publicKey: vector.creatorPublicKey), "\(vector.name)")
        }
    }

    @Test("Transitions give the shared bytes, and their signatures verify")
    func transitions() throws {
        #expect(Set(vectors.transitions.map(\.operation)) == Set(SignedTransition.allCases.map(\.rawValue)))
        for vector in vectors.transitions {
            let message = try vectors.propose(named: vector.propose).messages().transition(
                try #require(SignedTransition(rawValue: vector.operation)),
                signer: vector.signerPublicKey, timestamp: vector.timestamp
            )
            #expect(hex(message) == vector.message, "\(vector.operation)")
            #expect(verifier.verify(signature: vector.signature, message: message,
                                    publicKey: vector.signerPublicKey), "\(vector.operation)")
        }
    }

    @Test("Rejected times are rejected before verifying")
    func rejectedTimes() throws {
        #expect(vectors.rejectedTimes.count == 9)
        for time in vectors.rejectedTimes {
            #expect(!TimestampFormat.isValidV2(time.value), "\(time.name)")
        }
    }
}
