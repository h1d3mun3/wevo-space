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
        func verify(signature: String, message: String, publicKey: String) -> Bool { true }
    }

    // MARK: - Simulated Peer

    /// Answers like GET /v1/sync/proposes: strictly after `after`, sorted by updatedAt, and with
    /// both `after` and the returned updatedAt cut to whole seconds, as they are on the wire.
    private actor SimulatedPeer: SyncPeerFetching {
        private let records: [(id: UUID, updatedAt: Date)]
        /// Requests answered before the peer starts to fail; nil means it never fails.
        private var remainingRequests: Int?
        private var cancelsPullOnFailure = false

        init(updatedAt dates: [Date]) {
            records = dates.map { (UUID(), $0) }
        }

        var ids: [UUID] { records.map(\.id) }

        func allowRequests(_ count: Int?) { remainingRequests = count }

        /// Cancels the pulling task when a request fails, as the scheduler does on shutdown.
        func cancelPullOnFailure() { cancelsPullOnFailure = true }

        func fetchProposes(from peerURL: String, after: Date?, limit: Int, offset: Int) async throws -> [ProposeResponse] {
            if let remaining = remainingRequests {
                guard remaining > 0 else {
                    if cancelsPullOnFailure { withUnsafeCurrentTask { $0?.cancel() } }
                    throw Abort(.tooManyRequests)
                }
                remainingRequests = remaining - 1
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

    private func makeService(_ app: Application, peer: SimulatedPeer) -> SyncService {
        SyncService(
            app: app, peers: ["https://node-b.example.com"], syncSecret: nil,
            peerClient: peer, verifier: AcceptAllVerifier(), pageSize: 10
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

    @Test("A pull that is cancelled does not use the database any more")
    func testCancelledPullSavesNoCheckpoint() async throws {
        try await withApp { app in
            let peer = SimulatedPeer(updatedAt: dates(count: 20, from: past, every: 120))
            let service = makeService(app, peer: peer)

            await peer.allowRequests(1)
            await peer.cancelPullOnFailure()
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
}
