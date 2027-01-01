import Crypto
import Vapor

/// An act on an existing propose. The raw value is the word that is signed.
enum SignedTransition: String, CaseIterable {
    case signed, honored, parted, dissolved
}

/// The messages signed over the life of one propose, in the layout of its signature version.
protocol SignedMessages {
    var proposed: Data { get }
    func transition(_ transition: SignedTransition, signer: String, timestamp: String) throws -> Data
}

/// The v1 messages of one propose: plain concatenation, frozen (see Decision 0006).
struct SignedMessageV1: SignedMessages {
    /// As it was signed. Create takes the string the client sent; everything later uses upper case.
    let proposeId: String
    let contentHash: String
    let creatorPublicKey: String
    let counterpartyPublicKeys: [String]
    let createdAt: String

    var proposed: Data {
        Data("proposed.\(proposeId)\(contentHash)\(creatorPublicKey)\(counterpartyPublicKeys.sorted().joined())\(createdAt)".utf8)
    }

    func transition(_ transition: SignedTransition, signer: String, timestamp: String) -> Data {
        Data("\(transition.rawValue).\(proposeId)\(contentHash)\(signer)\(timestamp)".utf8)
    }
}

extension Propose {
    /// The messages of this stored propose, whose counterparties must be loaded.
    func signedMessages() throws -> any SignedMessages {
        switch MessageLayout(rawValue: signatureVersion) {
        case .v1:
            SignedMessageV1(
                proposeId: try requireID().uuidString,
                contentHash: contentHash,
                creatorPublicKey: creatorPublicKey,
                counterpartyPublicKeys: counterparties.map(\.publicKey),
                createdAt: createdAt
            )
        case .v2:
            try SignedMessageV2(
                proposeId: try requireID(),
                contentHash: contentHash,
                creatorPublicKey: creatorPublicKey,
                counterpartyPublicKeys: counterparties.map(\.publicKey),
                createdAt: createdAt
            )
        case nil:
            throw Abort(.badRequest, reason: "Unsupported signatureVersion \(signatureVersion)")
        }
    }
}

/// The v2 messages of one propose: every field is preceded by its length, as a 4-byte big-endian
/// integer. The layout is permanent (see Decision 0006).
///
/// A value exists only for a propose that satisfies every rule of v2. The creator's key tells the
/// suite, and every other key has to be of the same one.
struct SignedMessageV2: SignedMessages {
    struct InvalidField: AbortError {
        let reason: String
        var status: HTTPResponseStatus { .badRequest }
    }

    /// Part of the layout, so it must not follow a later change of the server's own limits.
    static let counterpartyCounts = 1...64

    let proposed: Data
    /// Binds each transition to everything in `proposed`.
    let proposalHash: Data
    private let proposeId: Data
    private let suite: SignatureSuite

    init(
        proposeId: UUID,
        contentHash: String,
        creatorPublicKey: String,
        counterpartyPublicKeys: [String],
        createdAt: String
    ) throws {
        guard let hash = Self.bytes(ofLowercaseHex: contentHash), hash.count == 32 else {
            throw InvalidField(reason: "Invalid contentHash (expected 64 lowercase hex characters)")
        }
        guard let suite = SignatureSuite(publicKey: creatorPublicKey),
              let creator = suite.v2PublicKey(from: creatorPublicKey) else {
            throw InvalidField(reason: "Invalid creator public key (expected a canonical \(SignatureSuite.v2KeyAlgorithms) JWK)")
        }
        guard Self.counterpartyCounts.contains(counterpartyPublicKeys.count) else {
            throw InvalidField(reason: "Invalid number of counterparties")
        }
        let counterparties = try counterpartyPublicKeys.map { key in
            guard let raw = suite.v2PublicKey(from: key) else {
                throw InvalidField(reason: "Invalid counterparty public key (expected a canonical \(suite.keyAlgorithm) JWK)")
            }
            return raw
        }
        guard Set(counterparties).count == counterparties.count else {
            throw InvalidField(reason: "counterpartyPublicKeys must not contain duplicates")
        }
        guard !counterparties.contains(creator) else {
            throw InvalidField(reason: "The creator must not be one of the counterparties")
        }
        guard TimestampFormat.isValidV2(createdAt) else {
            throw InvalidField(reason: "Invalid createdAt (expected an existing time as YYYY-MM-DDTHH:MM:SS.sssZ)")
        }

        self.suite = suite
        self.proposeId = withUnsafeBytes(of: proposeId.uuid) { Data($0) }

        var message = Self.header("proposed", suite: suite)
        message.appendField(self.proposeId)
        message.appendField(hash)
        message.appendField(creator)
        message.appendField(Self.bigEndian(counterparties.count))
        for key in counterparties.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            message.appendField(key)
        }
        message.appendField(Data(createdAt.utf8))
        proposed = message
        proposalHash = Data(SHA256.hash(data: message))
    }

    func transition(_ transition: SignedTransition, signer: String, timestamp: String) throws -> Data {
        guard let signerKey = suite.v2PublicKey(from: signer) else {
            throw InvalidField(reason: "Invalid public key (expected a canonical \(suite.keyAlgorithm) JWK)")
        }
        guard TimestampFormat.isValidV2(timestamp) else {
            throw InvalidField(reason: "Invalid timestamp (expected an existing time as YYYY-MM-DDTHH:MM:SS.sssZ)")
        }
        var message = Self.header(transition.rawValue, suite: suite)
        message.appendField(proposeId)
        message.appendField(proposalHash)
        message.appendField(signerKey)
        message.appendField(Data(timestamp.utf8))
        return message
    }

    private static func header(_ operation: String, suite: SignatureSuite) -> Data {
        var header = Data()
        for text in ["wevo", String(MessageLayout.v2.rawValue), suite.rawValue, operation] {
            header.appendField(Data(text.utf8))
        }
        return header
    }

    fileprivate static func bigEndian(_ value: Int) -> Data {
        withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
    }

    private static func bytes(ofLowercaseHex text: String) -> Data? {
        let digits = Array("0123456789abcdef".utf8)
        let values = text.utf8.map { digits.firstIndex(of: $0) }
        guard values.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        for i in stride(from: 0, to: values.count, by: 2) {
            guard let high = values[i], let low = values[i + 1] else { return nil }
            bytes.append(UInt8(high << 4 | low))
        }
        return bytes
    }
}

private extension Data {
    mutating func appendField(_ field: Data) {
        append(SignedMessageV2.bigEndian(field.count))
        append(field)
    }
}
