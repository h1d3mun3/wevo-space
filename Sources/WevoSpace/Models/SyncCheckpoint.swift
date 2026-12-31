import Fluent
import Vapor

/// How far this node has pulled from one peer, with one set of signature suites.
final class SyncCheckpoint: Model, @unchecked Sendable {
    static let schema = "sync_checkpoints"

    @ID(key: .id)
    var id: UUID?

    /// See `key(peerURL:suites:)`. Versions before `mldsa65-v1` stored the bare peer URL here, and
    /// their row is left to them: after a rollback they continue from it.
    @Field(key: "peer_url")
    var key: String

    @Field(key: "last_sync_at")
    var lastSyncAt: Date

    init() {}

    init(key: String, lastSyncAt: Date) {
        self.key = key
        self.lastSyncAt = lastSyncAt
    }

    /// Records of an unsupported suite are skipped for good once a checkpoint has passed them.
    /// Because the key names the supported suites, a build that adds one starts without a
    /// checkpoint and fetches everything from each peer once more.
    static func key(peerURL: String, suites: [SignatureSuite] = SignatureSuite.allCases) -> String {
        // Sorted, so that reordering the cases in the source does not cause a refetch.
        "\(peerURL)#suites=\(suites.map(\.rawValue).sorted().joined(separator: ","))"
    }
}
