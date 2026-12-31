import Foundation

/// An act on an existing propose. The raw value is the word that is signed.
enum SignedTransition: String, CaseIterable {
    case signed, honored, parted, dissolved
}

/// The v1 messages of one propose: plain concatenation, frozen (see Decision 0006).
struct SignedMessageV1 {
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
    func signedMessages() throws -> SignedMessageV1 {
        SignedMessageV1(
            proposeId: try requireID().uuidString,
            contentHash: contentHash,
            creatorPublicKey: creatorPublicKey,
            counterpartyPublicKeys: counterparties.map(\.publicKey),
            createdAt: createdAt
        )
    }
}
