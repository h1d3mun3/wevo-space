@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import Crypto
import Foundation

/// The bytes signed in v1, written out in full. They are frozen: signatures made years ago must
/// keep verifying (Decision 0006). Never change these strings to make a test pass.
enum SignedMessageV1Samples {
    static let id = UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!
    static let contentHash = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
    static let createdAt = "2026-01-01T00:00:00.000Z"
    static let timestamp = "2026-01-02T03:04:05.678Z"

    static let creator = PublicKeySamples.creator
    static let signer = PublicKeySamples.counterparty
    /// Not in the signed order, which is `other` before `signer`.
    static let counterparties = [signer, PublicKeySamples.other]

    static let proposed = #"proposed.0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08{"crv":"P-256","kty":"EC","x":"axfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpY","y":"T-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU"}{"crv":"P-256","kty":"EC","x":"Xsvk0aYzCkTI9--VHUvxZebGtyHvramF-0FmG8bn_Ww","y":"hzRkDEmY_343SwbOGmSi7NgqsDY4T7g9mnmxJ6J9UDI"}{"crv":"P-256","kty":"EC","x":"fPJ7GI0DT36KUjgDBLUaw8CJaeJ38hs1pgtI_EdmmXg","y":"B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E"}2026-01-01T00:00:00.000Z"#

    static let signed = #"signed.0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08{"crv":"P-256","kty":"EC","x":"fPJ7GI0DT36KUjgDBLUaw8CJaeJ38hs1pgtI_EdmmXg","y":"B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E"}2026-01-02T03:04:05.678Z"#

    static let honored = #"honored.0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08{"crv":"P-256","kty":"EC","x":"fPJ7GI0DT36KUjgDBLUaw8CJaeJ38hs1pgtI_EdmmXg","y":"B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E"}2026-01-02T03:04:05.678Z"#

    static let parted = #"parted.0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08{"crv":"P-256","kty":"EC","x":"fPJ7GI0DT36KUjgDBLUaw8CJaeJ38hs1pgtI_EdmmXg","y":"B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E"}2026-01-02T03:04:05.678Z"#

    static let dissolved = #"dissolved.0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08{"crv":"P-256","kty":"EC","x":"fPJ7GI0DT36KUjgDBLUaw8CJaeJ38hs1pgtI_EdmmXg","y":"B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E"}2026-01-02T03:04:05.678Z"#

    static func message(for transition: Transition) -> String {
        switch transition {
        case .sign: signed
        case .dissolve: dissolved
        case .honor: honored
        case .part: parted
        }
    }

    static func signAsCreator(_ message: String) throws -> String {
        try sign(message, scalar: 1)
    }

    static func signAsSigner(_ message: String) throws -> String {
        try sign(message, scalar: 2)
    }

    private static func sign(_ message: String, scalar: UInt8) throws -> String {
        try PublicKeySamples.privateKey(scalar: scalar).signature(for: Data(message.utf8))
            .derRepresentation.base64EncodedString()
    }
}

/// Signs the frozen strings and sends the signatures through every path that verifies them.
@Suite("Signed Message v1 Tests", .serialized)
struct SignedMessageV1Tests {
    private typealias Samples = SignedMessageV1Samples

    private func store(status: ProposeStatus, on app: Application) async throws {
        let propose = Propose(id: Samples.id, contentHash: Samples.contentHash, creatorPublicKey: Samples.creator,
                              creatorSignature: "stored-signature", createdAt: Samples.createdAt)
        propose.proposeStatus = status
        try await propose.save(on: app.db)
        for key in Samples.counterparties {
            try await ProposeCounterparty(proposeID: Samples.id, publicKey: key).save(on: app.db)
        }
    }

    private func create(proposeId: String, signing message: String, on app: Application) async throws -> HTTPStatus {
        var status = HTTPStatus.ok
        try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
            try req.content.encode(CreateProposeInput(
                proposeId: proposeId,
                contentHash: Samples.contentHash,
                creatorPublicKey: Samples.creator,
                creatorSignature: try Samples.signAsCreator(message),
                counterpartyPublicKeys: Samples.counterparties,
                createdAt: Samples.createdAt
            ))
        }, afterResponse: { status = $0.status })
        return status
    }

    @Test("Create verifies the frozen message")
    func create() async throws {
        try await withTestApp { app in
            let status = try await create(proposeId: Samples.id.uuidString, signing: Samples.proposed, on: app)
            #expect(status == .created)
        }
    }

    @Test("Create verifies the proposeId as it was sent, not in upper case")
    func createWithLowercaseID() async throws {
        try await withTestApp { app in
            let lowercase = Samples.id.uuidString.lowercased()
            let message = Samples.proposed.replacingOccurrences(of: Samples.id.uuidString, with: lowercase)

            let rejected = try await create(proposeId: lowercase, signing: Samples.proposed, on: app)
            #expect(rejected == .unauthorized)
            let accepted = try await create(proposeId: lowercase, signing: message, on: app)
            #expect(accepted == .created)
        }
    }

    @Test("Each transition verifies the frozen message", arguments: Transition.allCases)
    func transition(transition: Transition) async throws {
        try await withTestApp { app in
            try await store(status: transition.requiredStatus, on: app)
            try await app.testing().test(transition.method, transition.path(Samples.id), beforeRequest: { req in
                try transition.encodeBody(
                    &req, publicKey: Samples.signer,
                    signature: try Samples.signAsSigner(Samples.message(for: transition)),
                    timestamp: Samples.timestamp
                )
            }, afterResponse: { res async in
                #expect(res.status == .ok)
            })
        }
    }

    // MARK: - Peer sync

    /// A record on which the creator and one counterparty signed everything they can sign.
    private func fullySignedRecord() throws -> ProposeResponse {
        let propose = Propose(id: Samples.id, contentHash: Samples.contentHash, creatorPublicKey: Samples.creator,
                              creatorSignature: try Samples.signAsCreator(Samples.proposed), createdAt: Samples.createdAt)
        func byCreator(_ message: String) throws -> String {
            try Samples.signAsCreator(message.replacingOccurrences(of: Samples.signer, with: Samples.creator))
        }
        propose.honorCreatorSignature = try byCreator(Samples.honored)
        propose.honorCreatorTimestamp = Samples.timestamp
        propose.partCreatorSignature = try byCreator(Samples.parted)
        propose.partCreatorTimestamp = Samples.timestamp
        propose.creatorDissolveSignature = try byCreator(Samples.dissolved)
        propose.creatorDissolveTimestamp = Samples.timestamp

        let signer = ProposeCounterparty(proposeID: Samples.id, publicKey: Samples.signer)
        signer.signSignature = try Samples.signAsSigner(Samples.signed)
        signer.signTimestamp = Samples.timestamp
        signer.honorSignature = try Samples.signAsSigner(Samples.honored)
        signer.honorTimestamp = Samples.timestamp
        signer.partSignature = try Samples.signAsSigner(Samples.parted)
        signer.partTimestamp = Samples.timestamp
        signer.dissolveSignature = try Samples.signAsSigner(Samples.dissolved)
        signer.dissolveTimestamp = Samples.timestamp

        propose.$counterparties.value = [signer, ProposeCounterparty(proposeID: Samples.id, publicKey: PublicKeySamples.other)]
        return try ProposeResponse(from: propose)
    }

    @Test("Peer sync verifies the frozen messages, for a new and for a stored record", arguments: [false, true])
    func sync(alreadyStored: Bool) async throws {
        try await withTestApp { app in
            if alreadyStored { try await store(status: .proposed, on: app) }
            try await SyncService.upsertPropose(try fullySignedRecord(), on: app.db, logger: app.logger)

            let propose = try #require(try await Propose.find(Samples.id, on: app.db))
            #expect(propose.honorCreatorSignature != nil)
            #expect(propose.partCreatorSignature != nil)
            #expect(propose.creatorDissolveSignature != nil)

            let signer = try #require(try await ProposeCounterparty.query(on: app.db)
                .filter(\.$publicKey == Samples.signer).first())
            #expect(signer.signSignature != nil)
            #expect(signer.honorSignature != nil)
            #expect(signer.partSignature != nil)
            #expect(signer.dissolveSignature != nil)
        }
    }
}
