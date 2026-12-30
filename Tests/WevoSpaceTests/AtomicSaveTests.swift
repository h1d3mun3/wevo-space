@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import SQLKit
import Crypto
import Foundation

/// A propose must be stored together with all of its counterparties, or not at all.
@Suite("Atomic Save Tests", .serialized)
struct AtomicSaveTests {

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
            try await test(app)
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private struct AcceptAllVerifier: SignatureVerifier {
        func verify(signature: String, message: String, publicKey: String) -> Bool { true }
    }

    /// Lets the first counterparty row in and fails on the second, after the propose row is written.
    private func failSecondCounterpartyInsert(on db: any Database) async throws {
        let sql = try #require(db as? any SQLDatabase)
        try await sql.raw("""
            CREATE TRIGGER fail_second_counterparty BEFORE INSERT ON propose_counterparties
            WHEN (SELECT COUNT(*) FROM propose_counterparties) >= 1
            BEGIN SELECT RAISE(ABORT, 'injected counterparty failure'); END
            """).run()
    }

    private func stopFailing(on db: any Database) async throws {
        let sql = try #require(db as? any SQLDatabase)
        try await sql.raw("DROP TRIGGER fail_second_counterparty").run()
    }

    private func jwk(_ key: P256.Signing.PublicKey) -> String {
        let raw = key.rawRepresentation
        func encode(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return #"{"crv":"P-256","kty":"EC","x":"\#(encode(raw.prefix(32)))","y":"\#(encode(raw.suffix(32)))"}"#
    }

    private func expectRowCounts(proposes: Int, counterparties: Int, on db: any Database) async throws {
        #expect(try await Propose.query(on: db).count() == proposes)
        #expect(try await ProposeCounterparty.query(on: db).count() == counterparties)
    }

    @Test("Peer record is stored completely or not at all")
    func syncCreateIsAtomic() async throws {
        try await withApp { app in
            let id = UUID()
            let json = """
            {
                "id": "\(id.uuidString)",
                "contentHash": "test-hash",
                "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
                "creatorSignature": "creator-sig",
                "counterparties": [
                    {"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty))},
                    {"publicKey": \(PublicKeySamples.jsonString(jwk(P256.Signing.PrivateKey().publicKey)))}
                ],
                "status": "proposed",
                "signatureVersion": 1,
                "createdAt": "2026-01-01T00:00:00Z"
            }
            """
            let incoming = try JSONDecoder().decode(ProposeResponse.self, from: Data(json.utf8))
            func upsert() async throws {
                try await SyncService.upsertPropose(incoming, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())
            }

            try await failSecondCounterpartyInsert(on: app.db)
            await #expect(throws: (any Error).self) { try await upsert() }
            try await expectRowCounts(proposes: 0, counterparties: 0, on: app.db)

            try await stopFailing(on: app.db)
            try await upsert()
            try await expectRowCounts(proposes: 1, counterparties: 2, on: app.db)
        }
    }
}
