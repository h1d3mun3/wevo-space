@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import FluentSQLiteDriver
import Crypto
import Foundation

/// A P-256 participant for tests. An untagged key has only `x` and `y`, which records stored by
/// earlier releases may use.
struct P256Participant {
    let privateKey = P256.Signing.PrivateKey()
    let publicKey: String

    init(tagged: Bool = true) {
        let raw = privateKey.publicKey.rawRepresentation
        let coordinates = #""x":"\#(Self.base64URL(raw.prefix(32)))","y":"\#(Self.base64URL(raw.suffix(32)))""#
        publicKey = tagged ? #"{"crv":"P-256","kty":"EC",\#(coordinates)}"# : "{\(coordinates)}"
    }

    func sign(_ message: String) throws -> String {
        try privateKey.signature(for: Data(message.utf8)).derRepresentation.base64EncodedString()
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The four signed transitions of a stored propose.
enum Transition: CaseIterable {
    case sign, dissolve, honor, part

    var method: HTTPMethod { self == .dissolve ? .DELETE : .PATCH }

    var requiredStatus: ProposeStatus {
        self == .sign || self == .dissolve ? .proposed : .signed
    }

    private var word: String {
        switch self {
        case .sign: "signed"
        case .dissolve: "dissolved"
        case .honor: "honored"
        case .part: "parted"
        }
    }

    func path(_ id: UUID) -> String {
        let base = "v1/proposes/\(id.uuidString)"
        return self == .dissolve ? base : "\(base)/\(self)"
    }

    func message(id: UUID, contentHash: String, publicKey: String, timestamp: String) -> String {
        "\(word).\(id.uuidString)\(contentHash)\(publicKey)\(timestamp)"
    }

    func encodeBody(_ req: inout TestingHTTPRequest, publicKey: String, signature: String, timestamp: String) throws {
        if self == .sign {
            try req.content.encode(SignInput(signerPublicKey: publicKey, signature: signature, timestamp: timestamp))
        } else {
            try req.content.encode(TransitionInput(publicKey: publicKey, signature: signature, timestamp: timestamp))
        }
    }
}

@Suite("P-256 Verification Tests", .serialized)
struct P256VerificationTests {

    private struct ErrorBody: Decodable {
        let reason: String
    }

    private let contentHash = "content-hash"
    private let timestamp = "2026-01-02T00:00:00.000Z"

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.make(.testing)
        do {
            app.databases.use(.sqlite(.memory), as: .sqlite)
            app.migrations.add(CreateProposesTable())
            app.migrations.add(CreateCounterpartiesTable())
            app.migrations.add(AddSignatureVersionAndResetProposes())
            app.migrations.add(AddDissolveSignatureToPropose())
            app.migrations.add(AddPerPartyDissolveSignatures())
            try await app.autoMigrate()
            try routes(app)
            try app.register(collection: SyncController(syncSecret: "secret"))
            try await test(app)
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    /// Writes a propose straight to the database, as an already stored record.
    private func store(
        creatorKey: String,
        counterpartyKey: String,
        status: ProposeStatus,
        on app: Application
    ) async throws -> UUID {
        let id = UUID()
        let propose = Propose(
            id: id,
            contentHash: contentHash,
            creatorPublicKey: creatorKey,
            creatorSignature: "stored-signature",
            createdAt: "2026-01-01T00:00:00.000Z"
        )
        propose.proposeStatus = status
        try await propose.save(on: app.db)
        try await ProposeCounterparty(proposeID: id, publicKey: counterpartyKey).save(on: app.db)
        return id
    }

    private func send(
        _ transition: Transition,
        id: UUID,
        publicKey: String,
        signature: String,
        on app: Application,
        check: (TestingHTTPResponse) async throws -> Void
    ) async throws {
        try await app.testing().test(transition.method, transition.path(id), beforeRequest: { req in
            try transition.encodeBody(&req, publicKey: publicKey, signature: signature, timestamp: timestamp)
        }, afterResponse: check)
    }

    // MARK: - Transitions on stored records

    @Test("A stored key accepts a valid signature and rejects others",
          arguments: Transition.allCases, [true, false])
    func transitionWithStoredKey(transition: Transition, tagged: Bool) async throws {
        try await withApp { app in
            let creator = P256Participant(tagged: tagged)
            let signer = P256Participant(tagged: tagged)
            let id = try await store(creatorKey: creator.publicKey, counterpartyKey: signer.publicKey,
                                     status: transition.requiredStatus, on: app)
            let message = transition.message(id: id, contentHash: contentHash,
                                             publicKey: signer.publicKey, timestamp: timestamp)

            let rejected = [
                try signer.sign("another message"),
                try creator.sign(message),
                "not base64",
                Data("not DER".utf8).base64EncodedString(),
            ]
            for signature in rejected {
                try await send(transition, id: id, publicKey: signer.publicKey, signature: signature, on: app) { res in
                    #expect(res.status == .unauthorized)
                    let body = try res.content.decode(ErrorBody.self)
                    #expect(body.reason == "Signature verification failed")
                }
            }

            try await send(transition, id: id, publicKey: signer.publicKey, signature: try signer.sign(message), on: app) { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("A stored key without coordinates is a bad request", arguments: Transition.allCases)
    func transitionWithStoredKeyWithoutCoordinates(transition: Transition) async throws {
        try await withApp { app in
            let key = #"{"crv":"P-256","kty":"EC"}"#
            let id = try await store(creatorKey: P256Participant().publicKey, counterpartyKey: key,
                                     status: transition.requiredStatus, on: app)

            try await send(transition, id: id, publicKey: key, signature: "signature", on: app) { res in
                #expect(res.status == .badRequest)
                let body = try res.content.decode(ErrorBody.self)
                #expect(body.reason == "Invalid JWK public key format")
            }
        }
    }

    @Test("A stored key of no known suite is a bad request", arguments: Transition.allCases)
    func transitionWithUnknownKey(transition: Transition) async throws {
        try await withApp { app in
            for key in [#"{"alg":"ML-DSA-65","kty":"AKP","pub":"AAAA"}"#, "not-a-key"] {
                let id = try await store(creatorKey: P256Participant().publicKey, counterpartyKey: key,
                                         status: transition.requiredStatus, on: app)

                try await send(transition, id: id, publicKey: key, signature: "signature", on: app) { res in
                    #expect(res.status == .badRequest)
                    let body = try res.content.decode(ErrorBody.self)
                    #expect(body.reason == "Unsupported public key (no known signature suite)")
                }
            }
        }
    }

    // MARK: - Creation

    @Test("A key of another type is rejected on create", arguments: [
        #"{"alg":"ML-DSA-65","kty":"AKP","pub":"AAAA"}"#,
        #"{"crv":"Ed25519","kty":"OKP","x":"AAAA"}"#,
    ])
    func createWithAnotherKeyType(key: String) async throws {
        try await withApp { app in
            let valid = P256Participant().publicKey
            let cases = [
                (key, valid, "Invalid creator public key (expected P-256 JWK)"),
                (valid, key, "Invalid counterparty public key (expected P-256 JWK)"),
            ]
            for (creator, counterparty, reason) in cases {
                try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                    try req.content.encode(CreateProposeInput(
                        proposeId: UUID().uuidString,
                        contentHash: contentHash,
                        creatorPublicKey: creator,
                        creatorSignature: "signature",
                        counterpartyPublicKeys: [counterparty],
                        createdAt: "2026-01-01T00:00:00.000Z"
                    ))
                }, afterResponse: { res async throws in
                    #expect(res.status == .badRequest)
                    let body = try res.content.decode(ErrorBody.self)
                    #expect(body.reason == reason)
                })
            }
            let count = try await Propose.query(on: app.db).count()
            #expect(count == 0)
        }
    }

    // MARK: - Peer sync with the default verifier

    private func record(
        id: UUID,
        creatorKey: String,
        counterpartyKey: String,
        creatorSignature: String,
        signSignature: String? = nil
    ) throws -> ProposeResponse {
        let stored = Propose(
            id: id,
            contentHash: contentHash,
            creatorPublicKey: creatorKey,
            creatorSignature: creatorSignature,
            createdAt: "2026-01-01T00:00:00.000Z"
        )
        let participant = ProposeCounterparty(proposeID: id, publicKey: counterpartyKey)
        participant.signSignature = signSignature
        participant.signTimestamp = signSignature == nil ? nil : timestamp
        stored.$counterparties.value = [participant]
        return try ProposeResponse(from: stored)
    }

    private func pushBatch(_ records: [ProposeResponse], on app: Application) async throws {
        try await app.testing().test(.POST, "sync/proposes/batch", beforeRequest: { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: "secret")
            try req.content.encode(records)
        }, afterResponse: { res async throws in
            #expect(res.status == .ok)
        })
    }

    @Test("A synced record is stored only when its creator signature verifies")
    func syncCreation() async throws {
        try await withApp { app in
            let creator = P256Participant()
            let counterparty = P256Participant()
            let valid = UUID()
            let invalid = UUID()
            let message = "proposed.\(valid.uuidString)\(contentHash)\(creator.publicKey)\(counterparty.publicKey)2026-01-01T00:00:00.000Z"

            try await pushBatch([
                record(id: valid, creatorKey: creator.publicKey, counterpartyKey: counterparty.publicKey,
                       creatorSignature: try creator.sign(message)),
                record(id: invalid, creatorKey: creator.publicKey, counterpartyKey: counterparty.publicKey,
                       creatorSignature: try creator.sign("another message")),
            ], on: app)

            let accepted = try await Propose.find(valid, on: app.db)
            let skipped = try await Propose.find(invalid, on: app.db)
            #expect(accepted != nil)
            #expect(skipped == nil)
        }
    }

    @Test("A synced signature merges into a stored record only when it verifies", arguments: [true, false])
    func syncMerge(tagged: Bool) async throws {
        try await withApp { app in
            let creator = P256Participant(tagged: tagged)
            let signer = P256Participant(tagged: tagged)
            let id = try await store(creatorKey: creator.publicKey, counterpartyKey: signer.publicKey,
                                     status: .proposed, on: app)
            let message = Transition.sign.message(id: id, contentHash: contentHash,
                                                  publicKey: signer.publicKey, timestamp: timestamp)

            try await pushBatch([record(id: id, creatorKey: creator.publicKey, counterpartyKey: signer.publicKey,
                                        creatorSignature: "stored-signature",
                                        signSignature: try signer.sign("another message"))], on: app)
            let unchanged = try await Propose.find(id, on: app.db)
            #expect(unchanged?.proposeStatus == .proposed)

            try await pushBatch([record(id: id, creatorKey: creator.publicKey, counterpartyKey: signer.publicKey,
                                        creatorSignature: "stored-signature",
                                        signSignature: try signer.sign(message))], on: app)
            let merged = try await Propose.find(id, on: app.db)
            #expect(merged?.proposeStatus == .signed)
        }
    }

    @Test("A synced record with a key of no known suite is neither created nor signed")
    func syncUnknownKey() async throws {
        try await withApp { app in
            let creator = P256Participant()
            let key = #"{"alg":"ML-DSA-65","kty":"AKP","pub":"AAAA"}"#
            let new = UUID()
            let message = "proposed.\(new.uuidString)\(contentHash)\(creator.publicKey)\(key)2026-01-01T00:00:00.000Z"
            let existing = try await store(creatorKey: creator.publicKey, counterpartyKey: key,
                                           status: .proposed, on: app)

            try await pushBatch([
                record(id: new, creatorKey: creator.publicKey, counterpartyKey: key,
                       creatorSignature: try creator.sign(message)),
                record(id: existing, creatorKey: creator.publicKey, counterpartyKey: key,
                       creatorSignature: "stored-signature", signSignature: "signature"),
            ], on: app)

            let created = try await Propose.find(new, on: app.db)
            let merged = try await Propose.find(existing, on: app.db)
            #expect(created == nil)
            #expect(merged?.proposeStatus == .proposed)
        }
    }

    @Test("A valid signature under a stored key of another curve is not merged")
    func syncRelabelledKey() async throws {
        try await withApp { app in
            let creator = P256Participant()
            let signer = P256Participant()
            let relabelled = signer.publicKey.replacingOccurrences(of: "P-256", with: "P-384")
            let id = try await store(creatorKey: creator.publicKey, counterpartyKey: relabelled,
                                     status: .proposed, on: app)
            let message = Transition.sign.message(id: id, contentHash: contentHash,
                                                  publicKey: relabelled, timestamp: timestamp)

            try await pushBatch([record(id: id, creatorKey: creator.publicKey, counterpartyKey: relabelled,
                                        creatorSignature: "stored-signature",
                                        signSignature: try signer.sign(message))], on: app)

            let merged = try await Propose.find(id, on: app.db)
            #expect(merged?.proposeStatus == .proposed)
        }
    }
}
