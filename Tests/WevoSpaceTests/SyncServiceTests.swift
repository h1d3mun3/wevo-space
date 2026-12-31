@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import Foundation

@Suite("SyncService Tests", .serialized)
struct SyncServiceTests {

    // MARK: - App Setup

    private func withApp(test: (Application) async throws -> Void) async throws {
        let app = try await Application.make(.testing)
        do {
            app.databases.use(.sqlite(.memory), as: .sqlite)
            app.migrations.add(CreateProposesTable())
            app.migrations.add(CreateCounterpartiesTable())
            app.migrations.add(AddSignatureVersionAndResetProposes())
            app.migrations.add(AddDissolveSignatureToPropose())
            app.migrations.add(AddPerPartyDissolveSignatures())
            app.migrations.add(CreateSyncCheckpointsTable())
            try await app.autoMigrate()
            try await test(app)
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    // MARK: - Mock Verifiers

    /// Accepts every signature — used in tests that focus on merge logic, not cryptography.
    struct AcceptAllVerifier: SignatureVerifier {
        func verify(signature: String, message: Data, publicKey: String) -> Bool { true }
    }

    /// Rejects every signature — used to verify that invalid signatures are not adopted.
    struct RejectAllVerifier: SignatureVerifier {
        func verify(signature: String, message: Data, publicKey: String) -> Bool { false }
    }

    // MARK: - Mock Peer Client

    /// Tracks calls to fetchProposes and returns pre-configured pages.
    actor MockSyncPeerClient: SyncPeerFetching {
        private let pages: [[ProposeResponse]]
        private(set) var callCount = 0
        private(set) var capturedOffsets: [Int] = []
        private(set) var capturedLimits: Set<Int> = []

        init(pages: [[ProposeResponse]]) {
            self.pages = pages
        }

        func fetchProposes(from peerURL: String, after: Date?, limit: Int, offset: Int) async throws -> [ProposeResponse] {
            capturedOffsets.append(offset)
            capturedLimits.insert(limit)
            let index = callCount
            callCount += 1
            guard index < pages.count else { return [] }
            return pages[index]
        }
    }

    actor ThrowingPeerClient: SyncPeerFetching {
        func fetchProposes(from peerURL: String, after: Date?, limit: Int, offset: Int) async throws -> [ProposeResponse] {
            throw URLError(.notConnectedToInternet)
        }
    }

    // MARK: - Helpers

    /// Creates a minimal ProposeResponse with a unique ID for use as sync test data.
    private func makeProposeResponse(id: UUID = UUID()) throws -> ProposeResponse {
        let json = """
        {
            "id": "\(id.uuidString)",
            "contentHash": "test-hash",
            "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
            "creatorSignature": "creator-sig",
            "counterparties": [{"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty))}],
            "status": "proposed",
            "signatureVersion": 1,
            "createdAt": "2026-01-01T00:00:00Z"
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(ProposeResponse.self, from: json)
    }

    private func makeProposeResponse(id: UUID = UUID(), extraJSON: String) throws -> ProposeResponse {
        let json = """
        {
            "id": "\(id.uuidString)",
            "contentHash": "test-hash",
            "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
            "creatorSignature": "creator-sig",
            "counterparties": [{"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty))}],
            "status": "proposed",
            "signatureVersion": 1,
            "createdAt": "2026-01-01T00:00:00Z",
            \(extraJSON)
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(ProposeResponse.self, from: json)
    }

    private func makePage(count: Int) throws -> [ProposeResponse] {
        try (0..<count).map { _ in try makeProposeResponse() }
    }

    // MARK: - Pagination Tests

    @Test("Fetches multiple pages and merges all records")
    func testFetchesMultiplePagesAndMergesAll() async throws {
        try await withApp { app in
            // 240 records in 3 pages, each overlapping the previous one by 10
            let all = try makePage(count: 240)
            let mock = MockSyncPeerClient(pages: [Array(all[0..<100]), Array(all[90..<190]), Array(all[180..<240])])

            let service = SyncService(app: app, peers: ["https://node-b.example.com"], syncSecret: nil, peerClient: mock, verifier: AcceptAllVerifier())
            await service.pullFromAllPeers()

            let fetchCallCount = await mock.callCount
            let offsets = await mock.capturedOffsets

            #expect(fetchCallCount == 3)
            #expect(offsets == [0, 90, 180])
            #expect(await mock.capturedLimits == [100])

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 240)
        }
    }

    @Test("Stops after single page when count is below page size")
    func testStopsAfterSinglePage() async throws {
        try await withApp { app in
            let page = try makePage(count: 42)
            let mock = MockSyncPeerClient(pages: [page])

            let service = SyncService(app: app, peers: ["https://node-b.example.com"], syncSecret: nil, peerClient: mock, verifier: AcceptAllVerifier())
            await service.pullFromAllPeers()

            let fetchCallCount = await mock.callCount
            #expect(fetchCallCount == 1)

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 42)
        }
    }

    @Test("Stops at exact page size boundary when the last page has nothing new")
    func testStopsAtPageBoundaryWithNothingNew() async throws {
        try await withApp { app in
            // Exactly 100 records — fetches page 1 (100), then page 2 (the 10 that overlap) and stops
            let page1 = try makePage(count: 100)
            let page2 = Array(page1.suffix(10))
            let mock = MockSyncPeerClient(pages: [page1, page2])

            let service = SyncService(app: app, peers: ["https://node-b.example.com"], syncSecret: nil, peerClient: mock, verifier: AcceptAllVerifier())
            await service.pullFromAllPeers()

            let fetchCallCount = await mock.callCount
            #expect(fetchCallCount == 2)

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 100)
        }
    }

    @Test("Handles peer fetch error gracefully without throwing")
    func testHandlesFetchErrorGracefully() async throws {
        try await withApp { app in
            let service = SyncService(app: app, peers: ["https://unreachable.example.com"], syncSecret: nil, peerClient: ThrowingPeerClient(), verifier: AcceptAllVerifier())

            // Should not throw
            await service.pullFromAllPeers()

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 0)
        }
    }

    @Test("Syncs from multiple peers independently")
    func testSyncsFromMultiplePeers() async throws {
        try await withApp { app in
            let peer1Pages = [try makePage(count: 10)]
            let peer2Pages = [try makePage(count: 10)]
            let mock = MockSyncPeerClient(pages: peer1Pages + peer2Pages)

            let service = SyncService(
                app: app,
                peers: ["https://node-b.example.com", "https://node-c.example.com"],
                syncSecret: nil,
                peerClient: mock,
                verifier: AcceptAllVerifier()
            )
            await service.pullFromAllPeers()

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 20)
        }
    }

    @Test("Upsert is idempotent across sync cycles")
    func testUpsertIsIdempotent() async throws {
        try await withApp { app in
            let page = try makePage(count: 5)
            // Same page returned twice (simulates two sync cycles with no new data)
            let mock = MockSyncPeerClient(pages: [page, page])

            let service = SyncService(app: app, peers: ["https://node-b.example.com"], syncSecret: nil, peerClient: mock, verifier: AcceptAllVerifier())

            // First sync
            await service.pullFromAllPeers()
            // Second sync (same data)
            await service.pullFromAllPeers()

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 5)
        }
    }

    // MARK: - Signature Verification Tests

    @Test("Invalid creatorSignature causes propose to be skipped entirely")
    func testInvalidCreatorSignatureCausesSkip() async throws {
        try await withApp { app in
            let propose = try makeProposeResponse()
            try await SyncService.upsertPropose(propose, on: app.db, logger: app.logger, verifier: RejectAllVerifier())

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 0)
        }
    }

    @Test("Valid creatorSignature causes propose to be persisted")
    func testValidCreatorSignatureCausesPersistence() async throws {
        try await withApp { app in
            let propose = try makeProposeResponse()
            try await SyncService.upsertPropose(propose, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 1)
        }
    }

    @Test("Invalid honorCreatorSignature from peer is not adopted")
    func testInvalidHonorCreatorSignatureNotAdopted() async throws {
        try await withApp { app in
            // Seed propose without honor signature
            let id = UUID()
            let base = try makeProposeResponse(id: id)
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // Peer sends the same propose with an honor signature — but verifier rejects it
            let withHonor = try makeProposeResponse(
                id: id,
                extraJSON: #""honorCreatorSignature": "bad-sig", "honorCreatorTimestamp": "2026-01-02T00:00:00Z""#
            )
            try await SyncService.upsertPropose(withHonor, on: app.db, logger: app.logger, verifier: RejectAllVerifier())

            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.honorCreatorSignature == nil)
        }
    }

    @Test("Valid honorCreatorSignature from peer is adopted")
    func testValidHonorCreatorSignatureAdopted() async throws {
        try await withApp { app in
            let id = UUID()
            let base = try makeProposeResponse(id: id)
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let withHonor = try makeProposeResponse(
                id: id,
                extraJSON: #""honorCreatorSignature": "valid-sig", "honorCreatorTimestamp": "2026-01-02T00:00:00Z""#
            )
            try await SyncService.upsertPropose(withHonor, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.honorCreatorSignature == "valid-sig")
            #expect(stored?.honorCreatorTimestamp == "2026-01-02T00:00:00Z")
        }
    }

    @Test("When both nodes have a signature, local value is kept (first-writer wins)")
    func testConflictingSignaturesKeepsLocal() async throws {
        try await withApp { app in
            let id = UUID()

            // Seed with local honor signature
            let local = try makeProposeResponse(
                id: id,
                extraJSON: #""honorCreatorSignature": "local-sig", "honorCreatorTimestamp": "2026-01-01T00:00:00Z""#
            )
            try await SyncService.upsertPropose(local, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // Peer has a different honor signature (both are "valid" via AcceptAllVerifier)
            let peer = try makeProposeResponse(
                id: id,
                extraJSON: #""honorCreatorSignature": "peer-sig", "honorCreatorTimestamp": "2026-01-02T00:00:00Z""#
            )
            try await SyncService.upsertPropose(peer, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.honorCreatorSignature == "local-sig")
        }
    }

    @Test("Invalid counterparty signSignature from peer is not adopted during merge")
    func testInvalidCounterpartySignatureNotAdopted() async throws {
        try await withApp { app in
            let id = UUID()
            let base = try makeProposeResponse(id: id)
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // Peer sends a signSignature for the counterparty, but verifier rejects it
            let json = """
            {
                "id": "\(id.uuidString)",
                "contentHash": "test-hash",
                "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
                "creatorSignature": "creator-sig",
                "counterparties": [{"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty)), "signSignature": "bad-sig", "signTimestamp": "2026-01-02T00:00:00Z"}],
                "status": "proposed",
                "signatureVersion": 1,
                "createdAt": "2026-01-01T00:00:00Z"
            }
            """.data(using: .utf8)!
            let withSign = try JSONDecoder().decode(ProposeResponse.self, from: json)
            try await SyncService.upsertPropose(withSign, on: app.db, logger: app.logger, verifier: RejectAllVerifier())

            let cp = try await ProposeCounterparty.query(on: app.db).first()
            #expect(cp?.signSignature == nil)
        }
    }

    @Test("Valid counterparty signSignature from peer is adopted during merge")
    func testValidCounterpartySignatureAdopted() async throws {
        try await withApp { app in
            let id = UUID()
            let base = try makeProposeResponse(id: id)
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let json = """
            {
                "id": "\(id.uuidString)",
                "contentHash": "test-hash",
                "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
                "creatorSignature": "creator-sig",
                "counterparties": [{"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty)), "signSignature": "valid-sig", "signTimestamp": "2026-01-02T00:00:00Z"}],
                "status": "signed",
                "signatureVersion": 1,
                "createdAt": "2026-01-01T00:00:00Z"
            }
            """.data(using: .utf8)!
            let withSign = try JSONDecoder().decode(ProposeResponse.self, from: json)
            try await SyncService.upsertPropose(withSign, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let cp = try await ProposeCounterparty.query(on: app.db).first()
            #expect(cp?.signSignature == "valid-sig")
            #expect(cp?.signTimestamp == "2026-01-02T00:00:00Z")
        }
    }

    @Test("Signature without timestamp is rejected")
    func testSignatureWithoutTimestampIsRejected() async throws {
        try await withApp { app in
            let id = UUID()
            let base = try makeProposeResponse(id: id)
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // honorCreatorSignature present but no honorCreatorTimestamp
            let withHonor = try makeProposeResponse(
                id: id,
                extraJSON: #""honorCreatorSignature": "some-sig""#
            )
            try await SyncService.upsertPropose(withHonor, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.honorCreatorSignature == nil)
        }
    }

    // MARK: - #2 dissolvedAt integrity

    @Test("Peer-supplied dissolvedAt with no dissolve signature does NOT dissolve the propose")
    func testUnsignedDissolvedAtIsIgnored() async throws {
        try await withApp { app in
            let id = UUID()
            let base = try makeProposeResponse(id: id)
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // Peer re-submits the propose with dissolvedAt set but NO dissolve signature behind it.
            let poisoned = try makeProposeResponse(
                id: id,
                extraJSON: #""dissolvedAt": "2026-06-01T00:00:00Z""#
            )
            try await SyncService.upsertPropose(poisoned, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.status != ProposeStatus.dissolved.rawValue)
            #expect(stored?.dissolvedAt == nil)
        }
    }

    @Test("Verified dissolve signature dissolves the propose and derives dissolvedAt from the signed timestamp")
    func testVerifiedDissolveSignatureDrivesStatus() async throws {
        try await withApp { app in
            let id = UUID()
            let base = try makeProposeResponse(id: id)
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // Verified creator dissolve signature, plus a bogus peer-supplied dissolvedAt that must be ignored.
            let dissolved = try makeProposeResponse(
                id: id,
                extraJSON: #""creatorDissolveSignature": "sig", "creatorDissolveTimestamp": "2026-06-01T00:00:00Z", "dissolvedAt": "1999-01-01T00:00:00Z""#
            )
            try await SyncService.upsertPropose(dissolved, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.status == ProposeStatus.dissolved.rawValue)
            // Derived from the verified dissolve timestamp, NOT the peer-supplied "1999" value.
            #expect(stored?.dissolvedAt == "2026-06-01T00:00:00Z")
        }
    }

    // MARK: - #3 counterparty-set integrity

    @Test("Merge rejects a self-signed counterparty not in the creator-signed set (no forged parted)")
    func testUnknownCounterpartyRejectedOnMerge() async throws {
        try await withApp { app in
            let id = UUID()
            let base = try makeProposeResponse(id: id)  // one counterparty
            try await SyncService.upsertPropose(base, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // Peer injects an EXTRA attacker-owned counterparty carrying a valid self part signature.
            let json = """
            {
                "id": "\(id.uuidString)",
                "contentHash": "test-hash",
                "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
                "creatorSignature": "creator-sig",
                "counterparties": [
                    {"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty))},
                    {"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.other)), "partSignature": "sig", "partTimestamp": "2026-06-01T00:00:00Z"}
                ],
                "status": "proposed",
                "signatureVersion": 1,
                "createdAt": "2026-01-01T00:00:00Z"
            }
            """.data(using: .utf8)!
            let withPhantom = try JSONDecoder().decode(ProposeResponse.self, from: json)
            try await SyncService.upsertPropose(withPhantom, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            // The unauthorized counterparty must not be persisted and must not force .parted.
            let attacker = try await ProposeCounterparty.query(on: app.db).filter(\.$publicKey == PublicKeySamples.other).first()
            #expect(attacker == nil)
            #expect(try await ProposeCounterparty.query(on: app.db).count() == 1)
            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.status != ProposeStatus.parted.rawValue)
        }
    }

    @Test("Merge cannot downgrade an honored propose by injecting an unsigned phantom counterparty")
    func testPhantomCounterpartyCannotDowngradeHonored() async throws {
        try await withApp { app in
            let id = UUID()
            // Seed a fully honored propose (creator honor + the single counterparty honor).
            let honoredJSON = """
            {
                "id": "\(id.uuidString)",
                "contentHash": "test-hash",
                "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
                "creatorSignature": "creator-sig",
                "counterparties": [{"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty)), "signSignature": "s", "signTimestamp": "2026-01-01T00:00:00Z", "honorSignature": "h", "honorTimestamp": "2026-01-02T00:00:00Z"}],
                "honorCreatorSignature": "hc",
                "honorCreatorTimestamp": "2026-01-02T00:00:00Z",
                "status": "honored",
                "signatureVersion": 1,
                "createdAt": "2026-01-01T00:00:00Z"
            }
            """.data(using: .utf8)!
            let honored = try JSONDecoder().decode(ProposeResponse.self, from: honoredJSON)
            try await SyncService.upsertPropose(honored, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())
            let seeded = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(seeded?.status == ProposeStatus.honored.rawValue)

            // Peer injects an unsigned phantom counterparty.
            let phantomJSON = """
            {
                "id": "\(id.uuidString)",
                "contentHash": "test-hash",
                "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
                "creatorSignature": "creator-sig",
                "counterparties": [{"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty))}, {"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.another))}],
                "status": "proposed",
                "signatureVersion": 1,
                "createdAt": "2026-01-01T00:00:00Z"
            }
            """.data(using: .utf8)!
            let phantom = try JSONDecoder().decode(ProposeResponse.self, from: phantomJSON)
            try await SyncService.upsertPropose(phantom, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let stored = try await Propose.query(on: app.db).filter(\.$id == id).first()
            #expect(stored?.status == ProposeStatus.honored.rawValue)  // still honored
            let phantomCP = try await ProposeCounterparty.query(on: app.db).filter(\.$publicKey == PublicKeySamples.another).first()
            #expect(phantomCP == nil)
        }
    }

    // MARK: - M-2: pull loop is bounded

    @Test("Pull loop stops at maxPagesPerCycle so a peer returning full pages cannot spin it forever")
    func testPullLoopBoundedByMaxPages() async throws {
        try await withApp { app in
            // Peer always returns full pages (each == pageSize=2). Provide more than the cap of 3.
            let all = try makePage(count: 6)
            let pages = (0..<5).map { Array(all[$0..<($0 + 2)]) }  // overlapping by one
            let mock = MockSyncPeerClient(pages: pages)
            let service = SyncService(
                app: app, peers: ["https://evil.example.com"], syncSecret: nil,
                peerClient: mock, verifier: AcceptAllVerifier(),
                pageSize: 2, maxPagesPerCycle: 3, maxSecondsPerPeer: 30
            )
            await service.pullFromAllPeers()

            let calls = await mock.callCount
            #expect(calls == 3)  // stopped at the page cap; did not exhaust all 5 pages
            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 4)  // only the records of the 3 processed pages
        }
    }

    // MARK: - signatureVersion integrity

    // Version 2 is known, but it does not fit these P-256 keys.
    @Test("Rejects a propose with an unsupported signatureVersion", arguments: [0, 2, 3])
    func testRejectsUnsupportedSignatureVersion(version: Int) async throws {
        try await withApp { app in
            let id = UUID()
            let json = """
            {
                "id": "\(id.uuidString)",
                "contentHash": "test-hash",
                "creatorPublicKey": \(PublicKeySamples.jsonString(PublicKeySamples.creator)),
                "creatorSignature": "creator-sig",
                "counterparties": [{"publicKey": \(PublicKeySamples.jsonString(PublicKeySamples.counterparty))}],
                "status": "proposed",
                "signatureVersion": \(version),
                "createdAt": "2026-01-01T00:00:00Z"
            }
            """.data(using: .utf8)!
            let propose = try JSONDecoder().decode(ProposeResponse.self, from: json)

            // Even with an accept-all verifier, an unknown signatureVersion must not be persisted.
            try await SyncService.upsertPropose(propose, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())

            let count = try await Propose.query(on: app.db).count()
            #expect(count == 0)
        }
    }

    // MARK: - Input Validation Tests

    private func makeCreationRecord(
        id: UUID = UUID(),
        creator: String = PublicKeySamples.creator,
        counterparties: [String] = [PublicKeySamples.counterparty],
        createdAt: String = "2026-01-01T00:00:00Z"
    ) throws -> ProposeResponse {
        let object: [String: Any] = [
            "id": id.uuidString,
            "contentHash": "test-hash",
            "creatorPublicKey": creator,
            "creatorSignature": "creator-sig",
            "counterparties": counterparties.map { ["publicKey": $0] },
            "status": "proposed",
            "signatureVersion": 1,
            "createdAt": createdAt,
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(ProposeResponse.self, from: data)
    }

    private func upsert(_ record: ProposeResponse, on app: Application) async throws {
        try await SyncService.upsertPropose(record, on: app.db, logger: app.logger, verifier: AcceptAllVerifier())
    }

    @Test("Does not create a record with a malformed createdAt", arguments: TimestampSamples.rejected)
    func testSkipsMalformedCreatedAt(createdAt: String) async throws {
        try await withApp { app in
            try await upsert(try makeCreationRecord(createdAt: createdAt), on: app)

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 0)
        }
    }

    @Test("Creates a record with a well-formed createdAt", arguments: TimestampSamples.accepted)
    func testAcceptsWellFormedCreatedAt(createdAt: String) async throws {
        try await withApp { app in
            let id = UUID()
            try await upsert(try makeCreationRecord(id: id, createdAt: createdAt), on: app)

            let propose = try await Propose.find(id, on: app.db)
            #expect(propose?.createdAt == createdAt)
        }
    }

    @Test("Does not create a record with no counterparties or repeated counterparties",
          arguments: [[], [PublicKeySamples.counterparty, PublicKeySamples.counterparty]] as [[String]])
    func testSkipsInvalidCounterpartyList(counterparties: [String]) async throws {
        try await withApp { app in
            try await upsert(try makeCreationRecord(counterparties: counterparties), on: app)

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 0)
        }
    }

    @Test("Does not create a record with a malformed creator key", arguments: PublicKeySamples.malformed)
    func testSkipsMalformedCreatorKey(key: String) async throws {
        try await withApp { app in
            try await upsert(try makeCreationRecord(creator: key), on: app)

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 0)
        }
    }

    @Test("Does not create a record with a malformed counterparty key", arguments: PublicKeySamples.malformed)
    func testSkipsMalformedCounterpartyKey(key: String) async throws {
        try await withApp { app in
            try await upsert(try makeCreationRecord(counterparties: [PublicKeySamples.counterparty, key]), on: app)

            let dbCount = try await Propose.query(on: app.db).count()
            #expect(dbCount == 0)
        }
    }
}
