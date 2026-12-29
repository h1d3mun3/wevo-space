@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import FluentSQLiteDriver
import Crypto
import Foundation

// MARK: - JWK Helper (for testing)
private extension P256.Signing.PublicKey {
    var jwkString: String {
        let raw = rawRepresentation
        let x = raw.prefix(32).base64URLEncodedString()
        let y = raw.suffix(32).base64URLEncodedString()
        return #"{"crv":"P-256","kty":"EC","x":"\#(x)","y":"\#(y)"}"#
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

@Suite("ProposeController Tests", .serialized)
struct ProposeControllerTests {
    private func withApp(_ test: (Application) async throws -> ()) async throws {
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
            try await test(app)
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    // MARK: - Helpers

    private struct KeyPair {
        let privateKey: P256.Signing.PrivateKey
        let publicKeyBase64: String // JWK format

        init() {
            privateKey = P256.Signing.PrivateKey()
            publicKeyBase64 = privateKey.publicKey.jwkString
        }

        func sign(_ message: String) throws -> String {
            let data = Data(message.utf8)
            let sig = try privateKey.signature(for: data)
            return sig.derRepresentation.base64EncodedString()
        }
    }

    /// Creates a Propose for testing and returns its key data.
    /// v1 message: "proposed." + proposeId + contentHash + creatorPublicKey + sortedCounterpartyKeys + createdAt
    private func createPropose(
        app: Application,
        proposeId: UUID = UUID(),
        contentHash: String = "test-content-hash",
        createdAt: String = "2026-01-01T00:00:00Z",
        creatorKeyPair: KeyPair = KeyPair(),
        counterpartyKeyPair: KeyPair = KeyPair()
    ) async throws -> (proposeId: UUID, contentHash: String, createdAt: String, creator: KeyPair, counterparty: KeyPair) {
        // Single counterparty: sorted().joined() == publicKeyBase64
        let message = "proposed." + proposeId.uuidString + contentHash + creatorKeyPair.publicKeyBase64 + counterpartyKeyPair.publicKeyBase64 + createdAt
        let creatorSig = try creatorKeyPair.sign(message)

        let input = CreateProposeInput(
            proposeId: proposeId.uuidString,
            contentHash: contentHash,
            creatorPublicKey: creatorKeyPair.publicKeyBase64,
            creatorSignature: creatorSig,
            counterpartyPublicKeys: [counterpartyKeyPair.publicKeyBase64],
            createdAt: createdAt
        )

        try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
            try req.content.encode(input)
        }, afterResponse: { res async throws in
            #expect(res.status == .created)
        })

        return (proposeId, contentHash, createdAt, creatorKeyPair, counterpartyKeyPair)
    }

    // MARK: - POST /v1/proposes

    @Test("Can create a valid Propose")
    func createProposeSuccess() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-hash"
            let createdAt = "2026-01-01T00:00:00Z"
            let creator = KeyPair()
            let counterparty = KeyPair()

            // v1: "proposed." + proposeId + contentHash + creatorPublicKey + sortedCounterpartyKeys + createdAt
            let message = "proposed." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + counterparty.publicKeyBase64 + createdAt
            let creatorSig = try creator.sign(message)

            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: creatorSig,
                counterpartyPublicKeys: [counterparty.publicKeyBase64],
                createdAt: createdAt
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .created)

                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose != nil)
                #expect(propose?.contentHash == contentHash)
                #expect(propose?.proposeStatus == .proposed)
                #expect(propose?.creatorPublicKey == creator.publicKeyBase64)
                #expect(propose?.signatureVersion == 1)

                let counterparties = try await ProposeCounterparty.query(on: app.db)
                    .filter(\.$publicKey == counterparty.publicKeyBase64)
                    .all()
                #expect(counterparties.count == 1)
            })
        }
    }

    @Test("Creating a Propose with an invalid signature returns an error")
    func createProposeWithInvalidSignature() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-hash"
            let creator = KeyPair()
            let counterparty = KeyPair()
            let wrongSig = try creator.sign("wrong-message")

            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: wrongSig,
                counterpartyPublicKeys: [counterparty.publicKeyBase64],
                createdAt: "2026-01-01T00:00:00Z"
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .unauthorized)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose == nil)
            })
        }
    }

    @Test("Creating a Propose with old message format (without 'proposed.' prefix) returns unauthorized")
    func createProposeWithOldMessageFormatReturnsUnauthorized() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-hash"
            let createdAt = "2026-01-01T00:00:00Z"
            let creator = KeyPair()
            let counterparty = KeyPair()

            // Old format (no "proposed." prefix, no creatorPublicKey)
            let oldMessage = proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + createdAt
            let creatorSig = try creator.sign(oldMessage)

            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: creatorSig,
                counterpartyPublicKeys: [counterparty.publicKeyBase64],
                createdAt: createdAt
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .unauthorized)
            })
        }
    }

    @Test("Creating a Propose with an invalid JWK public key returns bad request")
    func createProposeWithInvalidJWKReturns400() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-hash"
            let createdAt = "2026-01-01T00:00:00Z"
            let counterparty = KeyPair()

            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: "not-a-valid-jwk",
                creatorSignature: "someSig",
                counterpartyPublicKeys: [counterparty.publicKeyBase64],
                createdAt: createdAt
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
    }

    @Test("Duplicate Propose creation with the same ID returns an error")
    func createDuplicateProposeReturnsConflict() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-hash"
            let createdAt = "2026-01-01T00:00:00Z"
            let creator = KeyPair()
            let counterparty = KeyPair()

            let message = "proposed." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + counterparty.publicKeyBase64 + createdAt
            let creatorSig = try creator.sign(message)

            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: creatorSig,
                counterpartyPublicKeys: [counterparty.publicKeyBase64],
                createdAt: createdAt
            )

            // First request succeeds
            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .created)
            })

            // Second request returns 409 Conflict
            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
        }
    }

    @Test("Invalid proposeId format returns an error")
    func createProposeWithInvalidIdFormat() async throws {
        try await withApp { app in
            let creator = KeyPair()
            let counterparty = KeyPair()
            let input = CreateProposeInput(
                proposeId: "not-a-uuid",
                contentHash: "test-hash",
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: "dummy",
                counterpartyPublicKeys: [counterparty.publicKeyBase64],
                createdAt: "2026-01-01T00:00:00Z"
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
    }

    @Test("createdAt must be a full ISO 8601 date-time", arguments: TimestampSamples.rejected)
    func createProposeWithMalformedCreatedAt(createdAt: String) async throws {
        try await withApp { app in
            let proposeId = UUID()
            let creator = KeyPair()
            let counterparty = KeyPair()
            // Correctly signed, so the format is the only reason to reject.
            let message = "proposed." + proposeId.uuidString + "test-hash" + creator.publicKeyBase64 + counterparty.publicKeyBase64 + createdAt
            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: "test-hash",
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: try creator.sign(message),
                counterpartyPublicKeys: [counterparty.publicKeyBase64],
                createdAt: createdAt
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .badRequest)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose == nil)
            })
        }
    }

    @Test("Well-formed createdAt variants are accepted", arguments: TimestampSamples.accepted)
    func createProposeWithWellFormedCreatedAt(createdAt: String) async throws {
        try await withApp { app in
            let created = try await createPropose(app: app, createdAt: createdAt)
            let propose = try await Propose.find(created.proposeId, on: app.db)
            #expect(propose?.createdAt == createdAt)
        }
    }

    @Test("Malformed public keys are rejected", arguments: PublicKeySamples.malformed)
    func createProposeWithMalformedPublicKey(key: String) async throws {
        try await withApp { app in
            let valid = KeyPair().publicKeyBase64
            for (creator, counterparty) in [(key, valid), (valid, key)] {
                let input = CreateProposeInput(
                    proposeId: UUID().uuidString,
                    contentHash: "test-hash",
                    creatorPublicKey: creator,
                    creatorSignature: "signature",
                    counterpartyPublicKeys: [counterparty],
                    createdAt: "2026-01-01T00:00:00Z"
                )

                try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                    try req.content.encode(input)
                }, afterResponse: { res async throws in
                    #expect(res.status == .badRequest)
                })
            }
            let count = try await Propose.query(on: app.db).count()
            #expect(count == 0)
        }
    }

    @Test("Empty counterpartyPublicKeys returns an error")
    func createProposeWithEmptyCounterpartiesReturnsBadRequest() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let creator = KeyPair()
            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: "test-hash",
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: "dummy",
                counterpartyPublicKeys: [],
                createdAt: "2026-01-01T00:00:00Z"
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
    }

    @Test("Creating a Propose with too many counterparties returns bad request")
    func createProposeWithTooManyCounterpartiesReturns400() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-hash"
            let createdAt = "2026-01-01T00:00:00Z"
            let creator = KeyPair()
            let keys = (0..<65).map { _ in KeyPair().publicKeyBase64 }
            let message = "proposed." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + keys.sorted().joined() + createdAt
            let sig = try creator.sign(message)

            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: sig,
                counterpartyPublicKeys: keys,
                createdAt: createdAt
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
    }

    @Test("Creating a Propose with duplicate counterparties returns bad request")
    func createProposeWithDuplicateCounterpartiesReturns400() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-hash"
            let createdAt = "2026-01-01T00:00:00Z"
            let creator = KeyPair()
            let cp = KeyPair()
            let keys = [cp.publicKeyBase64, cp.publicKeyBase64]
            let message = "proposed." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + keys.sorted().joined() + createdAt
            let sig = try creator.sign(message)

            let input = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: sig,
                counterpartyPublicKeys: keys,
                createdAt: createdAt
            )

            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
    }

    // MARK: - GET /v1/proposes/:id

    @Test("Can retrieve an existing Propose by ID")
    func getOnePropose() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, _) = try await createPropose(app: app)

            try await app.testing().test(.GET, "v1/proposes/\(proposeId)", afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try res.content.decode(ProposeResponse.self)
                #expect(propose.id == proposeId)
                #expect(propose.contentHash == contentHash)
                #expect(propose.status == ProposeStatus.proposed.rawValue)
                #expect(propose.signatureVersion == 1)
            })
        }
    }

    @Test("Non-existent ID returns 404")
    func getOneNotFound() async throws {
        try await withApp { app in
            try await app.testing().test(.GET, "v1/proposes/\(UUID())", afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
    }

    @Test("Fetching detail with invalid UUID format returns 400")
    func getOneWithInvalidUUIDReturnsBadRequest() async throws {
        try await withApp { app in
            try await app.testing().test(.GET, "v1/proposes/not-a-uuid", afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
    }

    // MARK: - PATCH /v1/proposes/:id/sign

    @Test("Counterparty signing transitions to signed state")
    func signProposeSuccess() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, counterparty) = try await createPropose(app: app)

            // sign message: "signed." + proposeId + contentHash + signerPublicKey + timestamp
            let signTimestamp = "2026-01-02T00:00:00Z"
            let message = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let sig = try counterparty.sign(message)
            let input = SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: sig, timestamp: signTimestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)

                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .signed)

                let cp = try await ProposeCounterparty.query(on: app.db)
                    .filter(\.$publicKey == counterparty.publicKeyBase64)
                    .first()
                #expect(cp?.signSignature == sig)
                #expect(cp?.signTimestamp == signTimestamp)
            })
        }
    }

    @Test("Signing with an invalid signature returns an error")
    func signProposeWithInvalidSignature() async throws {
        try await withApp { app in
            let (proposeId, _, _, _, counterparty) = try await createPropose(app: app)

            let signTimestamp = "2026-01-02T00:00:00Z"
            let wrongSig = try counterparty.sign("wrong-message")
            let input = SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: wrongSig, timestamp: signTimestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .unauthorized)

                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .proposed)
            })
        }
    }

    @Test("Signing with old message format (without 'signed.' prefix) returns unauthorized")
    func signProposeWithOldMessageFormatReturnsUnauthorized() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, counterparty) = try await createPropose(app: app)

            // Sign with old format (no "signed." prefix) — should be rejected
            let signTimestamp = "2026-01-02T00:00:00Z"
            let oldMessage = proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let sig = try counterparty.sign(oldMessage)
            let input = SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: sig, timestamp: signTimestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .unauthorized)
            })
        }
    }

    @Test("Signing a non-existent Propose returns 404")
    func signNonExistentProposeReturnsNotFound() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let input = SignInput(signerPublicKey: "dummy-key", signature: "dummy-sig", timestamp: "2026-01-01T00:00:00Z")

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
    }

    @Test("Non-counterparty signing returns 403")
    func signByNonCounterpartyReturnsForbidden() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, _) = try await createPropose(app: app)

            let thirdParty = KeyPair()
            let signTimestamp = "2026-01-02T00:00:00Z"
            let message = "signed." + proposeId.uuidString + contentHash + thirdParty.publicKeyBase64 + signTimestamp
            let sig = try thirdParty.sign(message)
            let input = SignInput(signerPublicKey: thirdParty.publicKeyBase64, signature: sig, timestamp: signTimestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .forbidden)
            })
        }
    }

    @Test("Same counterparty re-sending sign signature is idempotent")
    func signIdempotentForSameParty() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, counterparty) = try await createPropose(app: app)

            // First sign (proposed → signed)
            let signTimestamp = "2026-01-02T00:00:00Z"
            let message = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let sig = try counterparty.sign(message)
            let input = SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: sig, timestamp: signTimestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.query(on: app.db).filter(\.$id == proposeId).with(\.$counterparties).first()
                #expect(propose?.proposeStatus == .signed)
            })

            // Second sign (status is now .signed) → idempotent, returns 200 and preserves original signature
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.query(on: app.db).filter(\.$id == proposeId).with(\.$counterparties).first()
                #expect(propose?.counterparties.first?.signSignature == sig)
            })
        }
    }

    // MARK: - DELETE /v1/proposes/:id (dissolve)

    @Test("Creator can dissolve")
    func dissolveByCreator() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, _) = try await createPropose(app: app)

            // v1: "dissolved." + proposeId + contentHash + signerPublicKey + timestamp
            let timestamp = "2026-01-02T00:00:00Z"
            let message = "dissolved." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let sig = try creator.sign(message)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)

                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .dissolved)
            })
        }
    }

    @Test("Counterparty can dissolve")
    func dissolveByCounterparty() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, counterparty) = try await createPropose(app: app)

            let timestamp = "2026-01-02T00:00:00Z"
            let message = "dissolved." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + timestamp
            let sig = try counterparty.sign(message)
            let input = TransitionInput(publicKey: counterparty.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .dissolved)
            })
        }
    }

    @Test("Dissolving a non-existent Propose returns 404")
    func dissolveNonExistentProposeReturnsNotFound() async throws {
        try await withApp { app in
            let actor = KeyPair()
            let proposeId = UUID()
            let timestamp = "2026-01-02T00:00:00Z"
            let message = "dissolved." + proposeId.uuidString + "hash" + actor.publicKeyBase64 + timestamp
            let sig = try actor.sign(message)
            let input = TransitionInput(publicKey: actor.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
    }

    @Test("Dissolving with an invalid signature returns an error (wrong message signed by participant key)")
    func dissolveWithInvalidSignatureReturnsUnauthorized() async throws {
        try await withApp { app in
            let (proposeId, _, _, creator, _) = try await createPropose(app: app)

            let timestamp = "2026-01-02T00:00:00Z"
            let wrongSig = try creator.sign("wrong-message")
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: wrongSig, timestamp: timestamp)

            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .unauthorized)

                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .proposed)
            })
        }
    }

    @Test("Third party attempting to dissolve returns 403")
    func dissolveByThirdPartyReturnsForbidden() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, _) = try await createPropose(app: app)

            let thirdParty = KeyPair()
            let timestamp = "2026-01-02T00:00:00Z"
            let message = "dissolved." + proposeId.uuidString + contentHash + thirdParty.publicKeyBase64 + timestamp
            let sig = try thirdParty.sign(message)
            let input = TransitionInput(publicKey: thirdParty.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .forbidden)
            })
        }
    }

    @Test("Same party re-sending dissolve signature returns 200 (idempotent)")
    func dissolveSamePartyResendReturnsOk() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, _) = try await createPropose(app: app)

            let timestamp = "2026-01-02T00:00:00Z"
            let message = "dissolved." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let sig = try creator.sign(message)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: sig, timestamp: timestamp)

            // First dissolve → transitions to dissolved
            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            // Same party resends → 200 (idempotent)
            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })
        }
    }

    @Test("Second party can also submit their dissolve signature after state is dissolved")
    func dissolveBothPartiesRecordSignatures() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            let timestamp = "2026-01-02T00:00:00Z"

            // Creator dissolves first → transitions to dissolved, creator signature recorded
            let creatorMessage = "dissolved." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let creatorSig = try creator.sign(creatorMessage)
            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: creator.publicKeyBase64, signature: creatorSig, timestamp: timestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .dissolved)
                #expect(propose?.creatorDissolveSignature == creatorSig)
            })

            // Counterparty also submits their dissolve signature → 200, signature recorded
            let cpTimestamp = "2026-01-02T01:00:00Z"
            let cpMessage = "dissolved." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + cpTimestamp
            let cpSig = try counterparty.sign(cpMessage)
            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: counterparty.publicKeyBase64, signature: cpSig, timestamp: cpTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let cp = try await ProposeCounterparty.query(on: app.db)
                    .filter(\.$publicKey == counterparty.publicKeyBase64)
                    .first()
                #expect(cp?.dissolveSignature == cpSig)
                // Status unchanged
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .dissolved)
            })
        }
    }

    @Test("A Propose in signed state cannot be dissolved")
    func dissolveSignedProposeReturnsConflict() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            // Dissolve attempt → conflict
            let timestamp = "2026-01-02T00:00:00Z"
            let dissolveMessage = "dissolved." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let dissolveSig = try creator.sign(dissolveMessage)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: dissolveSig, timestamp: timestamp)

            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
        }
    }

    // MARK: - PATCH /v1/proposes/:id/honor

    @Test("Both parties honoring transitions to honored state")
    func honorBothPartiesSuccess() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            // v1: each signer signs a message containing their own public key
            let timestamp = "2026-01-03T00:00:00Z"
            let creatorHonorMessage = "honored." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let counterpartyHonorMessage = "honored." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + timestamp

            // Creator honors
            let creatorHonorSig = try creator.sign(creatorHonorMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: creator.publicKeyBase64, signature: creatorHonorSig, timestamp: timestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                // Still signed
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .signed)
            })

            // Counterparty honors → honored
            let counterpartyHonorSig = try counterparty.sign(counterpartyHonorMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: counterparty.publicKeyBase64, signature: counterpartyHonorSig, timestamp: timestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .honored)
            })
        }
    }

    @Test("Third party attempting to honor returns 403")
    func honorByThirdPartyReturnsForbidden() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            let thirdParty = KeyPair()
            let timestamp = "2026-01-03T00:00:00Z"
            let message = "honored." + proposeId.uuidString + contentHash + thirdParty.publicKeyBase64 + timestamp
            let sig = try thirdParty.sign(message)
            let input = TransitionInput(publicKey: thirdParty.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .forbidden)
            })
        }
    }

    @Test("Honoring with an invalid signature returns an error")
    func honorWithInvalidSignatureReturnsUnauthorized() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            let timestamp = "2026-01-03T00:00:00Z"
            let wrongSig = try creator.sign("wrong-message")
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: wrongSig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .unauthorized)
            })
        }
    }

    @Test("Honoring a non-existent Propose returns 404")
    func honorNonExistentProposeReturnsNotFound() async throws {
        try await withApp { app in
            let creator = KeyPair()
            let proposeId = UUID()
            let timestamp = "2026-01-03T00:00:00Z"
            let message = "honored." + proposeId.uuidString + "hash" + creator.publicKeyBase64 + timestamp
            let sig = try creator.sign(message)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
    }

    @Test("A Propose in proposed state cannot be honored")
    func honorProposedProposeReturnsConflict() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, _) = try await createPropose(app: app)

            let timestamp = "2026-01-03T00:00:00Z"
            let message = "honored." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let sig = try creator.sign(message)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
        }
    }

    @Test("Creator re-sending honor signature is idempotent")
    func honorIdempotentForCreator() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: try counterparty.sign(signMessage), timestamp: signTimestamp))
            }, afterResponse: { res async throws in #expect(res.status == .ok) })

            // Creator honors (status stays .signed — counterparty hasn't honored yet)
            let timestamp = "2026-01-03T00:00:00Z"
            let honorMessage = "honored." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let honorSig = try creator.sign(honorMessage)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: honorSig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .signed)
            })

            // Creator re-sends honor → idempotent, returns 200 and preserves original signature
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.honorCreatorSignature == honorSig)
            })
        }
    }

    @Test("Counterparty re-sending honor signature is idempotent even after .honored")
    func honorIdempotentForCounterpartyAfterHonored() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: try counterparty.sign(signMessage), timestamp: signTimestamp))
            }, afterResponse: { res async throws in #expect(res.status == .ok) })

            let timestamp = "2026-01-03T00:00:00Z"

            // Creator honors
            let creatorHonorMessage = "honored." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: creator.publicKeyBase64, signature: try creator.sign(creatorHonorMessage), timestamp: timestamp))
            }, afterResponse: { res async throws in #expect(res.status == .ok) })

            // Counterparty honors → .honored
            let cpHonorMessage = "honored." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + timestamp
            let cpHonorSig = try counterparty.sign(cpHonorMessage)
            let cpInput = TransitionInput(publicKey: counterparty.publicKeyBase64, signature: cpHonorSig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(cpInput)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.query(on: app.db).filter(\.$id == proposeId).with(\.$counterparties).first()
                #expect(propose?.proposeStatus == .honored)
            })

            // Counterparty re-sends honor (status is .honored) → idempotent, returns 200 and preserves original signature
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(cpInput)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.query(on: app.db).filter(\.$id == proposeId).with(\.$counterparties).first()
                #expect(propose?.counterparties.first?.honorSignature == cpHonorSig)
            })
        }
    }

    // MARK: - PATCH /v1/proposes/:id/part

    @Test("Creator parting immediately transitions to parted state")
    func partByCreatorImmediatelyTransitionsToParted() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            // v1: "parted." + proposeId + contentHash + signerPublicKey + timestamp
            let timestamp = "2026-01-03T00:00:00Z"
            let partMessage = "parted." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp

            // Creator parts → immediately parted
            let creatorPartSig = try creator.sign(partMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: creator.publicKeyBase64, signature: creatorPartSig, timestamp: timestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .parted)
            })
        }
    }

    @Test("Counterparty parting immediately transitions to parted state")
    func partByCounterpartyImmediatelyTransitionsToParted() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            let timestamp = "2026-01-03T00:00:00Z"
            let partMessage = "parted." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + timestamp

            // Counterparty parts → immediately parted
            let counterpartyPartSig = try counterparty.sign(partMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: counterparty.publicKeyBase64, signature: counterpartyPartSig, timestamp: timestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .parted)
            })
        }
    }

    @Test("Parting with an invalid signature returns an error")
    func partWithInvalidSignatureReturnsUnauthorized() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            let timestamp = "2026-01-03T00:00:00Z"
            let wrongSig = try creator.sign("wrong-message")
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: wrongSig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .unauthorized)
            })
        }
    }

    @Test("Parting a non-existent Propose returns 404")
    func partNonExistentProposeReturnsNotFound() async throws {
        try await withApp { app in
            let creator = KeyPair()
            let proposeId = UUID()
            let timestamp = "2026-01-03T00:00:00Z"
            let message = "parted." + proposeId.uuidString + "hash" + creator.publicKeyBase64 + timestamp
            let sig = try creator.sign(message)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
    }

    @Test("A Propose in proposed state cannot be parted")
    func partProposedProposeReturnsConflict() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, _) = try await createPropose(app: app)

            let timestamp = "2026-01-03T00:00:00Z"
            let message = "parted." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let sig = try creator.sign(message)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
        }
    }

    @Test("Same party re-sending part signature returns 200 (idempotent)")
    func partSamePartyResendReturnsOk() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            let timestamp = "2026-01-03T00:00:00Z"
            let partMessage = "parted." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let creatorPartSig = try creator.sign(partMessage)
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: creatorPartSig, timestamp: timestamp)

            // First part → immediately parted
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .parted)
            })

            // Same party resends → 200 (idempotent, no change)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })
        }
    }

    @Test("Second party can also submit their part signature after state is parted")
    func partBothPartiesRecordSignatures() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            let timestamp = "2026-01-03T00:00:00Z"

            // Creator parts first → immediately parted
            let creatorPartMessage = "parted." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let creatorPartSig = try creator.sign(creatorPartMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: creator.publicKeyBase64, signature: creatorPartSig, timestamp: timestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .parted)
                #expect(propose?.partCreatorSignature == creatorPartSig)
            })

            // Counterparty also submits their part signature → 200, signature recorded
            let cpPartMessage = "parted." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + timestamp
            let cpPartSig = try counterparty.sign(cpPartMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: counterparty.publicKeyBase64, signature: cpPartSig, timestamp: timestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let cp = try await ProposeCounterparty.query(on: app.db)
                    .filter(\.$publicKey == counterparty.publicKeyBase64)
                    .first()
                #expect(cp?.partSignature == cpPartSig)
                // Status unchanged
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .parted)
            })
        }
    }

    @Test("Third party attempting to part returns 403")
    func partByThirdPartyReturnsForbidden() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, _, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })

            let thirdParty = KeyPair()
            let timestamp = "2026-01-03T00:00:00Z"
            let message = "parted." + proposeId.uuidString + contentHash + thirdParty.publicKeyBase64 + timestamp
            let sig = try thirdParty.sign(message)
            let input = TransitionInput(publicKey: thirdParty.publicKeyBase64, signature: sig, timestamp: timestamp)

            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/part", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .forbidden)
            })
        }
    }

    // MARK: - Invalid transitions from terminal states

    @Test("A Propose in honored state cannot be dissolved")
    func dissolveHonoredProposeReturnsConflict() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → signed
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let counterpartySig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: counterpartySig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in #expect(res.status == .ok) })

            // signed → honored (each signer uses their own public key in the message)
            let timestamp = "2026-01-03T00:00:00Z"
            let creatorHonorMessage = "honored." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + timestamp
            let counterpartyHonorMessage = "honored." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + timestamp
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: creator.publicKeyBase64, signature: try creator.sign(creatorHonorMessage), timestamp: timestamp))
            }, afterResponse: { res async throws in #expect(res.status == .ok) })
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/honor", beforeRequest: { req in
                try req.content.encode(TransitionInput(publicKey: counterparty.publicKeyBase64, signature: try counterparty.sign(counterpartyHonorMessage), timestamp: timestamp))
            }, afterResponse: { res async throws in #expect(res.status == .ok) })

            // honored → dissolve attempt → conflict
            let dissolveTimestamp = "2026-01-04T00:00:00Z"
            let dissolveMessage = "dissolved." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + dissolveTimestamp
            let input = TransitionInput(publicKey: creator.publicKeyBase64, signature: try creator.sign(dissolveMessage), timestamp: dissolveTimestamp)

            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(input)
            }, afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
        }
    }

    // MARK: - Multiple counterparties (1:n)

    @Test("Two counterparties both signing transitions to signed state")
    func signWithTwoCounterpartiesTransitionsToSigned() async throws {
        try await withApp { app in
            let proposeId = UUID()
            let contentHash = "test-content-hash"
            let createdAt = "2026-01-01T00:00:00Z"
            let creator = KeyPair()
            let counterparty1 = KeyPair()
            let counterparty2 = KeyPair()

            // v1: "proposed." + proposeId + contentHash + creatorPublicKey + sortedCounterpartyKeys + createdAt
            let sortedKeys = [counterparty1.publicKeyBase64, counterparty2.publicKeyBase64].sorted().joined()
            let createMessage = "proposed." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + sortedKeys + createdAt
            let creatorSig = try creator.sign(createMessage)

            let createInput = CreateProposeInput(
                proposeId: proposeId.uuidString,
                contentHash: contentHash,
                creatorPublicKey: creator.publicKeyBase64,
                creatorSignature: creatorSig,
                counterpartyPublicKeys: [counterparty1.publicKeyBase64, counterparty2.publicKeyBase64],
                createdAt: createdAt
            )
            try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                try req.content.encode(createInput)
            }, afterResponse: { res async throws in
                #expect(res.status == .created)
            })

            // counterparty1 signs → still proposed (counterparty2 has not signed)
            let signTimestamp = "2026-01-02T00:00:00Z"
            let sign1Message = "signed." + proposeId.uuidString + contentHash + counterparty1.publicKeyBase64 + signTimestamp
            let sig1 = try counterparty1.sign(sign1Message)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty1.publicKeyBase64, signature: sig1, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .proposed)
            })

            // counterparty2 signs → transitions to signed
            let sign2Message = "signed." + proposeId.uuidString + contentHash + counterparty2.publicKeyBase64 + signTimestamp
            let sig2 = try counterparty2.sign(sign2Message)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty2.publicKeyBase64, signature: sig2, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let propose = try await Propose.find(proposeId, on: app.db)
                #expect(propose?.proposeStatus == .signed)
            })
        }
    }

    @Test("A Propose in dissolved state cannot be signed")
    func signDissolvedProposeReturnsConflict() async throws {
        try await withApp { app in
            let (proposeId, contentHash, _, creator, counterparty) = try await createPropose(app: app)

            // proposed → dissolved
            let dissolveTimestamp = "2026-01-02T00:00:00Z"
            let dissolveMessage = "dissolved." + proposeId.uuidString + contentHash + creator.publicKeyBase64 + dissolveTimestamp
            let dissolveInput = TransitionInput(publicKey: creator.publicKeyBase64, signature: try creator.sign(dissolveMessage), timestamp: dissolveTimestamp)
            try await app.testing().test(.DELETE, "v1/proposes/\(proposeId)", beforeRequest: { req in
                try req.content.encode(dissolveInput)
            }, afterResponse: { res async throws in #expect(res.status == .ok) })

            // dissolved → sign attempt → conflict
            let signTimestamp = "2026-01-02T00:00:00Z"
            let signMessage = "signed." + proposeId.uuidString + contentHash + counterparty.publicKeyBase64 + signTimestamp
            let sig = try counterparty.sign(signMessage)
            try await app.testing().test(.PATCH, "v1/proposes/\(proposeId)/sign", beforeRequest: { req in
                try req.content.encode(SignInput(signerPublicKey: counterparty.publicKeyBase64, signature: sig, timestamp: signTimestamp))
            }, afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
        }
    }
}
