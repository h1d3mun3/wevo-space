@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import Foundation

/// Runs several sync cycles against a simulated peer and checks that every record arrives.
@Suite("Sync Progress Tests", .serialized)
struct SyncProgressTests {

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

    private struct AcceptAllVerifier: SignatureVerifier {
        func verify(signature: String, message: Data, publicKey: String) -> Bool { true }
    }

    // MARK: - Simulated Peer

    /// Answers like GET /v1/sync/proposes: strictly after `after`, sorted by updatedAt, and with
    /// both `after` and the returned updatedAt cut to whole seconds, as they are on the wire.
    private actor SimulatedPeer: SyncPeerFetching {
        private var records: [(id: UUID, updatedAt: Date)]
        /// Requests answered before the peer starts to fail; nil means it never fails.
        private var remainingRequests: Int?
        private var cancelledRequest: Int?
        /// Records the peer updates just before it answers the given request (counted from 1).
        private var updatesBeforeRequest: [Int: [UUID]] = [:]
        private var requestCount = 0

        init(updatedAt dates: [Date]) {
            records = dates.map { (UUID(), $0) }
        }

        var ids: [UUID] { records.map(\.id) }

        func allowRequests(_ count: Int?) { remainingRequests = count }

        /// Cancels the pulling task during the given request (counted from 1), as the scheduler
        /// does on shutdown. The request itself still succeeds or fails as it would otherwise.
        func cancelPull(duringRequest request: Int) { cancelledRequest = request }

        func update(_ ids: [UUID], beforeRequest request: Int) { updatesBeforeRequest[request] = ids }

        func add(updatedAt: Date) { records.append((UUID(), updatedAt)) }

        func fetchProposes(from peerURL: String, after: Date?, limit: Int, offset: Int) async throws -> [ProposeResponse] {
            if requestCount + 1 == cancelledRequest { withUnsafeCurrentTask { $0?.cancel() } }
            if let remaining = remainingRequests {
                guard remaining > 0 else { throw Abort(.tooManyRequests) }
                remainingRequests = remaining - 1
            }
            requestCount += 1
            for id in updatesBeforeRequest[requestCount] ?? [] {
                let index = records.firstIndex { $0.id == id }!
                records[index].updatedAt = Date()
            }

            let cutoff = after.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) } ?? .distantPast
            return try records
                .filter { $0.updatedAt > cutoff }
                .sorted { ($0.updatedAt, $0.id.uuidString) < ($1.updatedAt, $1.id.uuidString) }
                .dropFirst(offset)
                .prefix(limit)
                .map(Self.response)
        }

        private static func response(id: UUID, updatedAt: Date) throws -> ProposeResponse {
            let json: [String: Any] = [
                "id": id.uuidString,
                "contentHash": "test-hash",
                "creatorPublicKey": PublicKeySamples.creator,
                "creatorSignature": "creator-sig",
                "counterparties": [["publicKey": PublicKeySamples.counterparty]],
                "status": "proposed",
                "signatureVersion": 1,
                "createdAt": "2026-01-01T00:00:00Z",
                "updatedAt": Int(updatedAt.timeIntervalSince1970.rounded(.down)),
            ]
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            return try decoder.decode(ProposeResponse.self, from: JSONSerialization.data(withJSONObject: json))
        }
    }

    // MARK: - Helpers

    /// A whole second two days ago, far outside the one-minute rewind of the checkpoint.
    private let past = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 172_800).rounded(.down))

    private func dates(count: Int, from start: Date, every interval: TimeInterval) -> [Date] {
        (0..<count).map { start.addingTimeInterval(Double($0) * interval) }
    }

    private func makeService(_ app: Application, peer: SimulatedPeer, maxPages: Int = 200) -> SyncService {
        SyncService(
            app: app, peers: ["https://node-b.example.com"], syncSecret: nil,
            peerClient: peer, verifier: AcceptAllVerifier(), pageSize: 10, maxPagesPerCycle: maxPages
        )
    }

    /// Expects every record of the peer to be stored locally.
    private func expectComplete(
        _ app: Application, peer: SimulatedPeer, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let local = try await Propose.query(on: app.db).all().compactMap(\.id)
        let missing = Set(await peer.ids).subtracting(local).count
        #expect(missing == 0, sourceLocation: sourceLocation)
    }

    private func checkpointDate(_ app: Application) async throws -> Date? {
        try await SyncCheckpoint.query(on: app.db).first()?.lastSyncAt
    }

    // MARK: - Errors part way

    @Test("A pull that fails part way in every cycle still completes")
    func testProgressIsKeptWhenEveryCycleFails() async throws {
        try await withApp { app in
            let peer = SimulatedPeer(updatedAt: dates(count: 200, from: past, every: 120))
            let service = makeService(app, peer: peer)

            for _ in 0..<8 {
                await peer.allowRequests(5)  // 50 records, then an error
                await service.pullFromAllPeers()
            }

            try await expectComplete(app, peer: peer)
        }
    }

    // The request during which the pull is cancelled fails (1) or is answered normally (nil).
    @Test("A cancelled pull saves no checkpoint", arguments: [1, nil])
    func testCancelledPullSavesNoCheckpoint(allowedRequests: Int?) async throws {
        try await withApp { app in
            let peer = SimulatedPeer(updatedAt: dates(count: 20, from: past, every: 120))
            let service = makeService(app, peer: peer)

            await peer.allowRequests(allowedRequests)
            await peer.cancelPull(duringRequest: 2)
            await Task { await service.pullFromAllPeers() }.value

            let checkpoint = try await checkpointDate(app)
            #expect(checkpoint == nil)
        }
    }

    @Test("A first pull that fails before any record arrives saves no checkpoint")
    func testFailureBeforeAnyRecordSavesNoCheckpoint() async throws {
        try await withApp { app in
            let peer = SimulatedPeer(updatedAt: dates(count: 20, from: past, every: 120))
            let service = makeService(app, peer: peer)

            await peer.allowRequests(0)
            await service.pullFromAllPeers()
            let checkpoint = try await checkpointDate(app)
            #expect(checkpoint == nil)

            await peer.allowRequests(nil)
            await service.pullFromAllPeers()
            try await expectComplete(app, peer: peer)
        }
    }

    // MARK: - Stopping early

    @Test("Cycles that stop early keep advancing through records close together in time")
    func testEarlyStopAdvancesThroughCloseRecords() async throws {
        try await withApp { app in
            // 200 records within 40 seconds, at most 30 per cycle
            let peer = SimulatedPeer(updatedAt: dates(count: 200, from: past, every: 0.2))
            let service = makeService(app, peer: peer, maxPages: 3)

            for _ in 0..<25 { await service.pullFromAllPeers() }

            try await expectComplete(app, peer: peer)
        }
    }

    @Test("Records with the same whole-second timestamp are not lost when a cycle stops between them")
    func testEarlyStopBetweenRecordsOfTheSameSecond() async throws {
        try await withApp { app in
            // At most 30 per cycle, so the first one stops within the last 10 records.
            let sameSecond = Array(repeating: past.addingTimeInterval(1000), count: 10)
            let peer = SimulatedPeer(updatedAt: dates(count: 25, from: past, every: 10) + sameSecond)
            let service = makeService(app, peer: peer, maxPages: 3)

            for _ in 0..<2 { await service.pullFromAllPeers() }

            try await expectComplete(app, peer: peer)
        }
    }

    @Test("The checkpoint never moves back when one second holds more records than a cycle")
    func testEarlyStopNeverMovesCheckpointBack() async throws {
        try await withApp { app in
            // Pulled up to `past`; the next 60 records all fall within the second that follows.
            let start = past.addingTimeInterval(60)
            try await SyncCheckpoint(key: SyncCheckpoint.key(peerURL: "https://node-b.example.com"), lastSyncAt: start).save(on: app.db)
            let peer = SimulatedPeer(updatedAt: dates(count: 60, from: past.addingTimeInterval(0.1), every: 0.01))

            for _ in 0..<3 { await makeService(app, peer: peer, maxPages: 3).pullFromAllPeers() }
            let checkpoint = try await checkpointDate(app)
            #expect(checkpoint == start)

            // Nothing was skipped: a cycle with enough room fetches the rest.
            await makeService(app, peer: peer).pullFromAllPeers()
            try await expectComplete(app, peer: peer)
        }
    }

    @Test("After an early stop the last minute is read again, so a late record is not missed")
    func testEarlyStopStillRereadsTheLastMinute() async throws {
        try await withApp { app in
            let now = Date()
            let peer = SimulatedPeer(updatedAt: dates(count: 40, from: now.addingTimeInterval(-10), every: 0.1))
            await makeService(app, peer: peer, maxPages: 3).pullFromAllPeers()

            // Becomes visible only now, with a timestamp older than what was already pulled.
            await peer.add(updatedAt: now.addingTimeInterval(-30))
            await makeService(app, peer: peer).pullFromAllPeers()

            try await expectComplete(app, peer: peer)
        }
    }

    // MARK: - Updates during paging

    // One record fits in the overlap between pages; 25 are more than two pages.
    @Test("Records updated on the peer during paging do not hide others", arguments: [1, 25])
    func testUpdatesDuringPagingSkipNothing(updated: Int) async throws {
        try await withApp { app in
            let peer = SimulatedPeer(updatedAt: dates(count: 200, from: past, every: 120))
            await peer.update(Array(await peer.ids.prefix(updated)), beforeRequest: 4)
            let service = makeService(app, peer: peer)

            for _ in 0..<3 { await service.pullFromAllPeers() }

            try await expectComplete(app, peer: peer)
        }
    }

    @Test("A large data set completes with errors, early stops and concurrent updates")
    func testLargePullCompletesUnderErrorsAndUpdates() async throws {
        try await withApp { app in
            let peer = SimulatedPeer(updatedAt: dates(count: 300, from: past, every: 0.5))
            let ids = await peer.ids
            // 30 updates: the simulated cycles take no time, so the updated records all stay within the
            // last minute, which every cycle reads again and must fit into one cycle.
            for request in 2...16 {
                await peer.update([ids[request * 3], ids[request * 5]], beforeRequest: request)
            }
            let service = makeService(app, peer: peer, maxPages: 6)

            for cycle in 0..<40 {
                await peer.allowRequests(cycle.isMultiple(of: 2) ? 4 : nil)
                await service.pullFromAllPeers()
            }

            try await expectComplete(app, peer: peer)
        }
    }
}
