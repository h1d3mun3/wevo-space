@testable import WevoSpace
import Crypto
import Foundation
import Testing

/// Checks the v2 layout against bytes written by hand from Decision 0006.
@Suite("Signed Message v2 Tests")
struct SignedMessageV2Tests {
    private static let id = UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!
    private static let idField: [UInt8] = [
        0, 0, 0, 16,
        0x0A, 0x1B, 0x2C, 0x3D, 0x4E, 0x5F, 0x4A, 0x6B, 0x8C, 0x7D, 0x9E, 0x0F, 0x1A, 0x2B, 0x3C, 0x4D,
    ]
    private static let contentHash = "00ff" + String(repeating: "1a", count: 30)
    private static let hashField = join([0, 0, 0, 32, 0x00, 0xFF], Array(repeating: 0x1A, count: 30))
    private static let time = "2026-01-02T03:04:05.678Z"
    private static let timeField = join([0, 0, 0, 24], Array("2026-01-02T03:04:05.678Z".utf8))
    /// F("wevo") F("2") F("mldsa65-v1")
    private static let headerFields = join(
        [0, 0, 0, 4], Array("wevo".utf8),
        [0, 0, 0, 1], Array("2".utf8),
        [0, 0, 0, 10], Array("mldsa65-v1".utf8)
    )

    private static func join(_ parts: [UInt8]...) -> [UInt8] { Array(parts.joined()) }

    /// Any 1,952 bytes are a key as far as the layout is concerned.
    private static func rawKey(_ first: UInt8) -> [UInt8] { join([first], Array(repeating: 7, count: 1951)) }
    private static func jwk(_ first: UInt8) -> String { MLDSA65JWK.encode(Data(rawKey(first))) }
    /// 1,952 is 0x07A0.
    private static func keyField(_ first: UInt8) -> [UInt8] { join([0, 0, 0x07, 0xA0], rawKey(first)) }

    private func messages(
        contentHash: String = Self.contentHash,
        creator: String = Self.jwk(1),
        counterparties: [String] = [Self.jwk(2)],
        createdAt: String = Self.time
    ) throws -> SignedMessageV2 {
        try SignedMessageV2(proposeId: Self.id, contentHash: contentHash, creatorPublicKey: creator,
                            counterpartyPublicKeys: counterparties, createdAt: createdAt)
    }

    @Test("proposed has the documented bytes, with counterparties in unsigned byte order")
    func proposed() throws {
        let expected = Self.join(
            Self.headerFields, [0, 0, 0, 8], Array("proposed".utf8),
            Self.idField, Self.hashField, Self.keyField(1),
            [0, 0, 0, 4], [0, 0, 0, 3], Self.keyField(0x02), Self.keyField(0x7F), Self.keyField(0x80),
            Self.timeField
        )

        for order in [[0x02, 0x7F, 0x80], [0x80, 0x7F, 0x02]] as [[UInt8]] {
            let messages = try messages(counterparties: order.map(Self.jwk))
            #expect(messages.proposed == Data(expected))
            #expect(messages.proposalHash == Data(SHA256.hash(data: Data(expected))))
        }
    }

    @Test("Transitions have the documented bytes", arguments: zip(
        [SignedTransition.signed, .honored, .parted, .dissolved],
        [(6, "signed"), (7, "honored"), (6, "parted"), (9, "dissolved")] as [(UInt8, String)]
    ))
    func transition(transition: SignedTransition, operation: (length: UInt8, word: String)) throws {
        let messages = try messages()
        let expected = Self.join(
            Self.headerFields, [0, 0, 0, operation.length], Array(operation.word.utf8),
            Self.idField, [0, 0, 0, 32], Array(messages.proposalHash), Self.keyField(2), Self.timeField
        )
        #expect(try messages.transition(transition, signer: Self.jwk(2), timestamp: Self.time) == Data(expected))
    }

    @Test("Messages have the lengths given in Decision 0006")
    func lengths() throws {
        let messages = try messages()
        func length(_ transition: SignedTransition) throws -> Int {
            try messages.transition(transition, signer: Self.jwk(2), timestamp: Self.time).count
        }
        #expect(messages.proposed.count == 4043)
        #expect(try length(.signed) == 2077)
        #expect(try length(.parted) == 2077)
        #expect(try length(.honored) == 2078)
        #expect(try length(.dissolved) == 2080)
    }

    private static let invalidContentHashes: [String] = {
        let prefix = String(contentHash.dropLast())
        return ["", contentHash.uppercased(), prefix, String(prefix.dropLast()), "\(contentHash)00", "\(prefix)g", "\(prefix)\u{FF10}"]
    }()

    @Test("Invalid contentHash is rejected", arguments: invalidContentHashes)
    func invalidContentHash(value: String) {
        #expect(throws: SignedMessageV2.InvalidField.self) { try messages(contentHash: value) }
    }

    @Test("Invalid participants are rejected")
    func invalidParticipants() throws {
        let many = (0..<65).map { Self.jwk(UInt8($0) + 100) }
        #expect(throws: Never.self) { try messages(counterparties: Array(many.prefix(64))) }

        let rejected: [(String, [String])] = [
            (PublicKeySamples.creator, [Self.jwk(2)]),
            (Self.jwk(1), [PublicKeySamples.counterparty]),
            (Self.jwk(1), [Self.jwk(2), PublicKeySamples.counterparty]),
            (Self.jwk(1), []),
            (Self.jwk(1), many),
            (Self.jwk(1), [Self.jwk(2), Self.jwk(2)]),
            (Self.jwk(1), [Self.jwk(2), Self.jwk(1)]),  // the creator as a counterparty
        ]
        for (creator, counterparties) in rejected {
            #expect(throws: SignedMessageV2.InvalidField.self) {
                try messages(creator: creator, counterparties: counterparties)
            }
        }
    }

    /// Clients see these reasons. A P-256 key is refused although it has a suite.
    @Test("A key that does not fit the layout is refused with its reason", arguments: [
        PublicKeySamples.creator, "not-a-key", Self.jwk(9) + " ",
    ])
    func refusedKey(key: String) throws {
        func reason(_ body: () throws -> some Any) -> String? {
            do {
                _ = try body()
                return nil
            } catch {
                return (error as? SignedMessageV2.InvalidField)?.reason
            }
        }
        let messages = try messages()
        #expect(reason { try self.messages(creator: key) }
            == "Invalid creator public key (expected a canonical ML-DSA-65 JWK)")
        #expect(reason { try self.messages(counterparties: [key]) }
            == "Invalid counterparty public key (expected a canonical ML-DSA-65 JWK)")
        #expect(reason { try messages.transition(.signed, signer: key, timestamp: Self.time) }
            == "Invalid public key (expected a canonical ML-DSA-65 JWK)")
    }

    @Test("Invalid times are rejected in every message", arguments: TimestampSamples.rejectedV2)
    func invalidTime(value: String) throws {
        let messages = try messages()
        #expect(throws: SignedMessageV2.InvalidField.self) { try self.messages(createdAt: value) }
        #expect(throws: SignedMessageV2.InvalidField.self) {
            try messages.transition(.signed, signer: Self.jwk(2), timestamp: value)
        }
    }
}
