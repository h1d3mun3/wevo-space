@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import Foundation

/// A server that is upgraded after its peers must end up with the records that its older version
/// could not read (#59).
@Suite("Sync Upgrade Tests", .serialized)
struct SyncUpgradeTests {
    private let peerURL = "https://node-b.example.com"

    /// Answers like GET /v1/sync/proposes, with times cut to whole seconds as they are on the wire.
    private actor Peer: SyncPeerFetching {
        private var records: [ProposeResponse] = []
        private var remainingRequests: Int?

        func add(_ record: ProposeResponse) { records.append(record) }

        /// Requests answered before the peer starts to fail; nil means it never fails.
        func allowRequests(_ count: Int?) { remainingRequests = count }

        func fetchProposes(from peerURL: String, after: Date?, limit: Int, offset: Int) async throws -> [ProposeResponse] {
            if let remaining = remainingRequests {
                guard remaining > 0 else { throw Abort(.tooManyRequests) }
                remainingRequests = remaining - 1
            }
            let cutoff = after.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) } ?? .distantPast
            let matching = records
                .filter { $0.updatedAt! > cutoff }
                .sorted { ($0.updatedAt!, $0.id.uuidString) < ($1.updatedAt!, $1.id.uuidString) }
            return Array(matching.dropFirst(offset).prefix(limit))
        }
    }

    // MARK: - Helpers

    private static let mldsaCreator = MLDSA65Participant()
    private static let mldsaCounterparty = MLDSA65Participant()

    private func daysAgo(_ days: Double) -> Date {
        Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - days * 86_400).rounded(.down))
    }

    /// A correctly signed record as the peer sends it.
    private func record(signatureVersion: Int, updatedAt: Date) throws -> ProposeResponse {
        let id = UUID()
        let p256 = P256Participant()
        let isV2 = signatureVersion == 2
        let propose = Propose(
            id: id, contentHash: String(repeating: "ab", count: 32),
            creatorPublicKey: isV2 ? Self.mldsaCreator.publicKey : p256.publicKey,
            creatorSignature: "", createdAt: "2026-01-01T00:00:00.000Z", signatureVersion: signatureVersion
        )
        propose.$counterparties.value = [ProposeCounterparty(
            proposeID: id, publicKey: isV2 ? Self.mldsaCounterparty.publicKey : PublicKeySamples.counterparty)]
        let message = try propose.signedMessages().proposed
        propose.creatorSignature = isV2
            ? try Self.mldsaCreator.sign(message)
            : try p256.privateKey.signature(for: message).derRepresentation.base64EncodedString()
        propose.updatedAt = updatedAt
        return try ProposeResponse(from: propose)
    }

    /// What a complete pull by an image without v2 support leaves in the database: the v1 records,
    /// and a checkpoint stored under the bare peer URL. It skips the others.
    private func pullWithOldImage(_ records: [ProposeResponse], at date: Date, on app: Application) async throws {
        for record in records where record.signatureVersion == 1 {
            try await SyncService.upsertPropose(record, on: app.db, logger: app.logger)
        }
        let row = try await SyncCheckpoint.query(on: app.db).filter(\.$key == peerURL).first()
            ?? SyncCheckpoint(key: peerURL, lastSyncAt: date)
        row.lastSyncAt = date
        try await row.save(on: app.db)
    }

    private func pull(from peer: Peer, on app: Application) async {
        await SyncService(app: app, peers: [peerURL], syncSecret: nil, peerClient: peer).pullFromAllPeers()
    }

    private func storedIDs(on app: Application) async throws -> Set<UUID> {
        Set(try await Propose.query(on: app.db).all().compactMap(\.id))
    }

    // MARK: - Tests

    @Test("Records skipped by the old version arrive after an upgrade")
    func upgrade() async throws {
        try await withTestApp { app in
            let peer = Peer()
            let records = [
                try record(signatureVersion: 1, updatedAt: daysAgo(3)),
                try record(signatureVersion: 2, updatedAt: daysAgo(2)),
            ]
            for record in records { await peer.add(record) }

            try await pullWithOldImage(records, at: daysAgo(1), on: app)
            #expect(try await storedIDs(on: app) == [records[0].id])

            await pull(from: peer, on: app)
            let stored = try await storedIDs(on: app)
            #expect(stored == Set(records.map(\.id)))
        }
    }

    @Test("Records skipped during a rollback arrive after upgrading again")
    func rollbackAndUpgrade() async throws {
        try await withTestApp { app in
            let peer = Peer()
            await peer.add(try record(signatureVersion: 2, updatedAt: daysAgo(5)))
            await pull(from: peer, on: app)
            // This build last ran four days ago, and the old image since then.
            let checkpoint = try #require(try await SyncCheckpoint.query(on: app.db).first())
            checkpoint.lastSyncAt = daysAgo(4)
            try await checkpoint.save(on: app.db)
            let during = [
                try record(signatureVersion: 1, updatedAt: daysAgo(3)),
                try record(signatureVersion: 2, updatedAt: daysAgo(2)),
            ]
            for record in during { await peer.add(record) }
            try await pullWithOldImage(during, at: daysAgo(1), on: app)
            #expect(try await storedIDs(on: app).count == 2)

            await pull(from: peer, on: app)
            #expect(try await storedIDs(on: app).count == 3)
        }
    }

    @Test("The row of the old version is not touched, and later pulls use the new one")
    func separateRows() async throws {
        try await withTestApp { app in
            let oldDate = daysAgo(1)
            try await pullWithOldImage([], at: oldDate, on: app)
            for _ in 0..<2 { await pull(from: Peer(), on: app) }

            let rows = try await SyncCheckpoint.query(on: app.db).all()
            #expect(rows.count == 2)
            #expect(rows.first { $0.key == peerURL }?.lastSyncAt == oldDate)
            // Written out: changing this key makes every server fetch everything again.
            let key = "https://node-b.example.com#suites=mldsa65-v1,p256-v1"
            #expect(try #require(rows.first { $0.key == key }).lastSyncAt > oldDate)
        }
    }

    @Test("The checkpoint key depends on the set of suites, not on their order")
    func checkpointKey() {
        let key = SyncCheckpoint.key(peerURL: peerURL, suites: [.p256V1, .mldsa65V1])
        #expect(key == SyncCheckpoint.key(peerURL: peerURL, suites: [.mldsa65V1, .p256V1]))
        #expect(key != SyncCheckpoint.key(peerURL: peerURL, suites: [.p256V1]))
    }

    @Test("Fetching existing records again changes nothing, including updatedAt")
    func refetchChangesNothing() async throws {
        try await withTestApp { app in
            let peer = Peer()
            for version in [1, 2] { await peer.add(try record(signatureVersion: version, updatedAt: daysAgo(3))) }
            await pull(from: peer, on: app)

            func snapshot() async throws -> [String] {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                encoder.dateEncodingStrategy = .secondsSince1970
                let stored = try await Propose.query(on: app.db).with(\.$counterparties).sort(\.$id).all()
                return try stored.map { String(decoding: try encoder.encode(ProposeResponse(from: $0)), as: UTF8.self) }
            }
            let before = try await snapshot()
            #expect(before.count == 2)

            try await SyncCheckpoint.query(on: app.db).delete()
            await pull(from: peer, on: app)
            #expect(try await snapshot() == before)
        }
    }

    @Test("A large refetch completes over several cycles when each one stops early")
    func largeRefetch() async throws {
        try await withTestApp { app in
            let peer = Peer()
            // One in five was skipped by the old version.
            var records: [ProposeResponse] = []
            for i in 0..<1000 {
                records.append(try record(signatureVersion: i.isMultiple(of: 5) ? 2 : 1,
                                          updatedAt: daysAgo(3).addingTimeInterval(Double(i))))
            }
            for record in records { await peer.add(record) }
            try await pullWithOldImage(records, at: daysAgo(1), on: app)
            #expect(try await storedIDs(on: app).count == 800)

            var cycles = 0
            while try await storedIDs(on: app).count < records.count, cycles < 20 {
                await peer.allowRequests(3)
                await pull(from: peer, on: app)
                cycles += 1
            }
            #expect(try await storedIDs(on: app) == Set(records.map(\.id)))
            #expect(cycles > 1)
        }
    }
}
