@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import FluentSQLiteDriver
import SQLKit
import Crypto
import Foundation

/// A propose must be stored together with all of its counterparties, or not at all.
@Suite("Atomic Save Tests", .serialized)
struct AtomicSaveTests {

    /// Holds each propose insert back until `parties` of them have arrived.
    private struct InsertRendezvous: AsyncModelMiddleware {
        actor Arrivals {
            private(set) var count = 0
            func arrive() { count += 1 }
        }

        let parties: Int
        let arrivals = Arrivals()

        func create(model: Propose, on db: any Database, next: any AnyAsyncModelResponder) async throws {
            await arrivals.arrive()
            // Gives up after 5 seconds so that a missing party fails the test instead of hanging it.
            for _ in 0..<500 {
                if await arrivals.count >= parties { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try await next.create(model, on: db)
        }
    }

    private func withApp(
        database: SQLiteConfiguration = .memory,
        _ test: (Application) async throws -> Void
    ) async throws {
        let app = try await Application.make(.testing)
        do {
            app.databases.use(.sqlite(database), as: .sqlite)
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

    /// A correctly signed create request with two counterparties.
    private func makeCreateInput(id: UUID) throws -> CreateProposeInput {
        let creator = P256.Signing.PrivateKey()
        let creatorKey = jwk(creator.publicKey)
        let counterpartyKeys = (0..<2).map { _ in jwk(P256.Signing.PrivateKey().publicKey) }
        let createdAt = "2026-01-01T00:00:00Z"
        let message = "proposed." + id.uuidString + "test-hash" + creatorKey + counterpartyKeys.sorted().joined() + createdAt
        return CreateProposeInput(
            proposeId: id.uuidString,
            contentHash: "test-hash",
            creatorPublicKey: creatorKey,
            creatorSignature: try creator.signature(for: Data(message.utf8)).derRepresentation.base64EncodedString(),
            counterpartyPublicKeys: counterpartyKeys,
            createdAt: createdAt
        )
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

    @Test("POST /v1/proposes stores the propose completely or not at all")
    func createIsAtomic() async throws {
        try await withApp { app in
            let input = try makeCreateInput(id: UUID())
            func post(expecting status: HTTPStatus) async throws {
                try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                    try req.content.encode(input)
                }, afterResponse: { res async in
                    #expect(res.status == status)
                })
            }

            try await failSecondCounterpartyInsert(on: app.db)
            try await post(expecting: .internalServerError)
            try await expectRowCounts(proposes: 0, counterparties: 0, on: app.db)

            try await stopFailing(on: app.db)
            try await post(expecting: .created)
            try await expectRowCounts(proposes: 1, counterparties: 2, on: app.db)
        }
    }

    @Test("Concurrent creates with the same ID give one 201 and 409 for the rest")
    func concurrentCreateWithSameID() async throws {
        // A file database, so that the second insert waits for the first transaction to finish.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("atomic-\(UUID()).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        try await withApp(database: .file(path)) { app in
            let input = try makeCreateInput(id: UUID())
            // Both requests are past the duplicate check before either one inserts.
            app.databases.middleware.use(InsertRendezvous(parties: 2), on: .sqlite)

            let statuses = try await withThrowingTaskGroup(of: HTTPStatus.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        var status = HTTPStatus.ok
                        try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
                            try req.content.encode(input)
                        }, afterResponse: { res async in
                            status = res.status
                        })
                        return status
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }

            #expect(statuses.map(\.code).sorted() == [201, 409])
            try await expectRowCounts(proposes: 1, counterparties: 2, on: app.db)
        }
    }
}
