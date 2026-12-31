@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import Foundation

/// v2 proposes through the public endpoints.
@Suite("v2 Propose Tests", .serialized)
struct V2ProposeTests {
    private let vectors = SharedV2Vectors.shared

    // MARK: - Requests

    private func send(
        _ transition: SignedTransition, id: UUID, publicKey: String, signature: String, timestamp: String, on app: Application
    ) async throws -> HTTPStatus {
        let request = Transition(transition)
        var status = HTTPStatus.ok
        try await app.testing().test(request.method, request.path(id), beforeRequest: { req in
            try request.encodeBody(&req, publicKey: publicKey, signature: signature, timestamp: timestamp)
        }, afterResponse: { status = $0.status })
        return status
    }

    /// Stores the propose of a transition vector in the state in which that transition is allowed.
    private func store(for transition: SignedTransition, propose: SharedV2Vectors.Propose, on app: Application) async throws -> UUID {
        let stored = try propose.stored()
        stored.proposeStatus = Transition(transition).requiredStatus
        try await stored.save(on: app.db)
        try await stored.counterparties.create(on: app.db)
        return try stored.requireID()
    }

    // MARK: - Shared vectors

    @Test("The shared transitions are accepted")
    func sharedTransitions() async throws {
        for vector in vectors.transitions {
            try await withTestApp { app in
                let transition = try #require(SignedTransition(rawValue: vector.operation))
                let id = try await store(for: transition, propose: vectors.propose(named: vector.propose), on: app)
                let status = try await send(transition, id: id, publicKey: vector.signerPublicKey,
                                            signature: vector.signature, timestamp: vector.timestamp, on: app)
                #expect(status == .ok, "\(vector.operation)")
            }
        }
    }

    @Test("The shared rejected transitions are rejected, and for the stated reason")
    func sharedRejectedTransitions() async throws {
        #expect(vectors.rejectedTransitions.count == 9)
        for rejected in vectors.rejectedTransitions {
            try await withTestApp { app in
                let vector = rejected.apply(to: vectors.transitions[0])
                let transition = try #require(SignedTransition(rawValue: vector.operation))
                let id = try await store(for: transition, propose: vectors.propose(named: vector.propose), on: app)
                let status = try await send(transition, id: id, publicKey: vector.signerPublicKey,
                                            signature: vector.signature, timestamp: vector.timestamp, on: app)
                // Every input case has a key that is not one of the participants, byte for byte.
                #expect(status == (rejected.rejectedBy == .input ? .forbidden : .unauthorized), "\(rejected.name)")
            }
        }
    }

    @Test("The shared rejected times are rejected in transitions")
    func sharedRejectedTransitionTimes() async throws {
        try await withTestApp { app in
            let vector = vectors.transitions[0]
            let transition = try #require(SignedTransition(rawValue: vector.operation))
            let id = try await store(for: transition, propose: vectors.propose(named: vector.propose), on: app)
            for time in vectors.rejectedTimes {
                let status = try await send(transition, id: id, publicKey: vector.signerPublicKey,
                                            signature: time.timestampSignature, timestamp: time.value, on: app)
                #expect(status == .badRequest, "\(time.name)")
            }
        }
    }

    @Test("A stored ML-DSA-65 key in a v1 record cannot sign the v1 message")
    func newSuiteKeyInV1Record() async throws {
        try await withTestApp { app in
            let signer = MLDSA65Participant()
            let id = UUID()
            let propose = Propose(id: id, contentHash: "hash", creatorPublicKey: PublicKeySamples.creator,
                                  creatorSignature: "signature", createdAt: "2026-01-01T00:00:00.000Z")
            try await propose.save(on: app.db)
            try await ProposeCounterparty(proposeID: id, publicKey: signer.publicKey).save(on: app.db)

            let timestamp = "2026-01-02T00:00:00.000Z"
            let signature = try signer.sign(Data("signed.\(id.uuidString)hash\(signer.publicKey)\(timestamp)".utf8))
            let status = try await send(.signed, id: id, publicKey: signer.publicKey, signature: signature,
                                        timestamp: timestamp, on: app)
            #expect(status == .badRequest)
        }
    }
}

extension SharedV2Vectors.Propose {
    /// The propose as a database row, with its counterparties loaded.
    func stored() throws -> Propose {
        let id = try #require(UUID(uuidString: proposeId))
        let propose = Propose(id: id, contentHash: contentHash, creatorPublicKey: creatorPublicKey,
                              creatorSignature: signature, createdAt: createdAt, signatureVersion: signatureVersion)
        propose.$counterparties.value = counterpartyPublicKeys.map { ProposeCounterparty(proposeID: id, publicKey: $0) }
        return propose
    }
}

extension Transition {
    init(_ transition: SignedTransition) {
        self = switch transition {
        case .signed: .sign
        case .honored: .honor
        case .parted: .part
        case .dissolved: .dissolve
        }
    }
}
