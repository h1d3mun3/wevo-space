import Vapor

/// The rules for a propose that is about to be stored, whether a client or a peer sent it.
enum NewProposeRules {
    /// Upper bound on counterparties per propose: a single self-signed request could otherwise
    /// carry tens of thousands of entries and trigger that many row inserts (storage/CPU
    /// amplification DoS).
    static let maxCounterparties = 64

    /// Checks everything but the signature, and returns the messages to verify signatures with.
    /// All keys must belong to one suite that signs the layout of `signatureVersion`, so a propose
    /// never mixes suites.
    /// - Parameter signedProposeId: The propose ID as the creator signed it. Only v1 signs the text;
    ///   v2 only checks its form.
    static func check(
        signatureVersion: Int,
        proposeId: UUID,
        signedProposeId: String,
        contentHash: String,
        creatorPublicKey: String,
        counterpartyPublicKeys: [String],
        createdAt: String
    ) throws -> any SignedMessages {
        guard let layout = MessageLayout(rawValue: signatureVersion) else {
            throw Abort(.badRequest, reason: "Unsupported signatureVersion \(signatureVersion)")
        }
        guard !counterpartyPublicKeys.isEmpty else {
            throw Abort(.badRequest, reason: "counterpartyPublicKeys must contain at least one entry")
        }
        guard counterpartyPublicKeys.count <= maxCounterparties else {
            throw Abort(.badRequest, reason: "Too many counterparties (max \(maxCounterparties))")
        }
        guard Set(counterpartyPublicKeys).count == counterpartyPublicKeys.count else {
            throw Abort(.badRequest, reason: "counterpartyPublicKeys must not contain duplicates")
        }

        switch layout {
        case .v1:
            let suite = SignatureSuite.p256V1
            guard suite.isValidForNewPropose(publicKey: creatorPublicKey) else {
                throw Abort(.badRequest, reason: "Invalid creator public key (expected P-256 JWK)")
            }
            guard counterpartyPublicKeys.allSatisfy(suite.isValidForNewPropose(publicKey:)) else {
                throw Abort(.badRequest, reason: "Invalid counterparty public key (expected P-256 JWK)")
            }
            guard TimestampFormat.isValid(createdAt) else {
                throw Abort(.badRequest, reason: "Invalid createdAt format (expected ISO 8601 date-time with time zone)")
            }
            return SignedMessageV1(
                proposeId: signedProposeId,
                contentHash: contentHash,
                creatorPublicKey: creatorPublicKey,
                counterpartyPublicKeys: counterpartyPublicKeys,
                createdAt: createdAt
            )
        case .v2:
            // UUID(uuidString:) is not strict on macOS: it ignores everything after a NUL.
            guard signedProposeId.utf8.count == 36 else {
                throw Abort(.badRequest, reason: "Invalid proposeId format")
            }
            // Checks the other rules of v2 itself.
            return try SignedMessageV2(
                proposeId: proposeId,
                contentHash: contentHash,
                creatorPublicKey: creatorPublicKey,
                counterpartyPublicKeys: counterpartyPublicKeys,
                createdAt: createdAt
            )
        }
    }
}
