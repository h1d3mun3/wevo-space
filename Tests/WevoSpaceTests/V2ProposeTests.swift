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

    private func create(_ propose: SharedV2Vectors.Propose, on app: Application) async throws -> HTTPStatus {
        try await create(CreateProposeInput(
            proposeId: propose.proposeId,
            contentHash: propose.contentHash,
            creatorPublicKey: propose.creatorPublicKey,
            creatorSignature: propose.signature,
            counterpartyPublicKeys: propose.counterpartyPublicKeys,
            createdAt: propose.createdAt,
            signatureVersion: propose.signatureVersion
        ), on: app)
    }

    private func create(_ input: CreateProposeInput, on app: Application) async throws -> HTTPStatus {
        var status = HTTPStatus.ok
        try await app.testing().test(.POST, "v1/proposes", beforeRequest: { req in
            try req.content.encode(input)
        }, afterResponse: { status = $0.status })
        return status
    }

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

    @Test("The shared proposes are created")
    func sharedProposes() async throws {
        try await withTestApp { app in
            for propose in vectors.proposes {
                #expect(try await create(propose, on: app) == .created, "\(propose.name)")
                let stored = try await Propose.find(UUID(uuidString: propose.proposeId), on: app.db)
                #expect(stored?.signatureVersion == 2)
            }
        }
    }

    @Test("The shared rejected proposes are rejected, and for the stated reason")
    func sharedRejectedProposes() async throws {
        try await withTestApp { app in
            #expect(vectors.rejectedProposes.count == 23)
            for rejected in vectors.rejectedProposes {
                let status = try await create(rejected.apply(to: vectors.proposes[0]), on: app)
                #expect(status == (rejected.rejectedBy == .input ? .badRequest : .unauthorized), "\(rejected.name)")
            }
            #expect(try await Propose.query(on: app.db).count() == 0)
        }
    }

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

    @Test("The shared rejected times are rejected in proposes")
    func sharedRejectedCreationTimes() async throws {
        try await withTestApp { app in
            for time in vectors.rejectedTimes {
                var propose = vectors.proposes[0]
                propose.createdAt = time.value
                propose.signature = time.createdAtSignature
                let status = try await create(propose, on: app)
                #expect(status == .badRequest, "\(time.name)")
            }
        }
    }

    // MARK: - Life cycle and rules outside the vectors

    /// A create request signed over the v2 messages, for participants made in the test.
    private func input(
        id: UUID = UUID(), creator: MLDSA65Participant, counterparties: [String], signatureVersion: Int? = 2
    ) throws -> CreateProposeInput {
        let hash = String(repeating: "ab", count: 32)
        let createdAt = "2026-01-01T00:00:00.000Z"
        // Limits are checked before the signature, so an input without v2 messages needs none.
        let messages = try? SignedMessageV2(proposeId: id, contentHash: hash, creatorPublicKey: creator.publicKey,
                                            counterpartyPublicKeys: counterparties, createdAt: createdAt)
        return CreateProposeInput(
            proposeId: id.uuidString, contentHash: hash, creatorPublicKey: creator.publicKey,
            creatorSignature: try creator.sign(messages?.proposed ?? Data()), counterpartyPublicKeys: counterparties,
            createdAt: createdAt, signatureVersion: signatureVersion
        )
    }

    @Test("A propose goes through its whole life in v2", arguments: [
        ([SignedTransition.signed, .honored], ProposeStatus.honored),
        ([.signed, .parted], .parted),
        ([.dissolved], .dissolved),
    ])
    func lifeCycle(transitions: [SignedTransition], finalStatus: ProposeStatus) async throws {
        try await withTestApp { app in
            let creator = MLDSA65Participant(), counterparty = MLDSA65Participant()
            let id = UUID()
            let created = try await create(input(id: id, creator: creator, counterparties: [counterparty.publicKey]), on: app)
            #expect(created == .created)
            let stored = try #require(try await Propose.query(on: app.db).with(\.$counterparties).first())
            let messages = try stored.signedMessages()

            for transition in transitions {
                let signers = transition == .signed ? [counterparty] : [counterparty, creator]
                for signer in signers {
                    let timestamp = "2026-01-02T00:00:00.000Z"
                    let message = try messages.transition(transition, signer: signer.publicKey, timestamp: timestamp)
                    let status = try await send(transition, id: id, publicKey: signer.publicKey,
                                                signature: signer.sign(message), timestamp: timestamp, on: app)
                    #expect(status == .ok)
                }
            }
            let final = try await Propose.find(id, on: app.db)
            #expect(final?.proposeStatus == finalStatus)
        }
    }

    @Test("64 counterparties are accepted and 65 are not")
    func counterpartyLimit() async throws {
        try await withTestApp { app in
            let creator = MLDSA65Participant()
            let keys = (0..<65).map { _ in MLDSA65Participant().publicKey }
            for (count, expected) in [(65, HTTPStatus.badRequest), (64, .created)] {
                let status = try await create(input(creator: creator, counterparties: Array(keys.prefix(count))), on: app)
                #expect(status == expected)
            }
        }
    }

    // On macOS, UUID(uuidString:) ignores everything after a NUL.
    @Test("proposeId must be exactly the 36-character form", arguments: ["\0", "\0abc", " ", "abc"])
    func proposeIdWithSuffix(suffix: String) async throws {
        try await withTestApp { app in
            var propose = vectors.proposes[0]
            propose.proposeId += suffix
            let status = try await create(propose, on: app)
            #expect(status == .badRequest)
        }
    }

    @Test("A missing signatureVersion means 1, which does not fit ML-DSA-65 keys")
    func missingSignatureVersion() async throws {
        try await withTestApp { app in
            let input = try input(creator: MLDSA65Participant(), counterparties: [MLDSA65Participant().publicKey],
                                  signatureVersion: nil)
            #expect(try await create(input, on: app) == .badRequest)
        }
    }

    @Test("Proposes that mix suites are rejected in both versions", arguments: [1, 2])
    func mixedSuites(signatureVersion: Int) async throws {
        try await withTestApp { app in
            let p256 = P256Participant(), mldsa = MLDSA65Participant()
            let id = UUID()
            let hash = String(repeating: "ab", count: 32)
            let createdAt = "2026-01-01T00:00:00.000Z"
            for (creator, counterparty) in [(p256.publicKey, mldsa.publicKey), (mldsa.publicKey, p256.publicKey)] {
                let message = SignedMessageV1(proposeId: id.uuidString, contentHash: hash, creatorPublicKey: creator,
                                              counterpartyPublicKeys: [counterparty], createdAt: createdAt).proposed
                let signature = creator == p256.publicKey
                    ? try p256.privateKey.signature(for: message).derRepresentation.base64EncodedString()
                    : try mldsa.sign(message)
                let status = try await create(CreateProposeInput(
                    proposeId: id.uuidString, contentHash: hash, creatorPublicKey: creator, creatorSignature: signature,
                    counterpartyPublicKeys: [counterparty], createdAt: createdAt, signatureVersion: signatureVersion
                ), on: app)
                #expect(status == .badRequest)
            }
        }
    }

    @Test("A v1 propose with an explicit signatureVersion of 1 is accepted, and with 2 it is not")
    func explicitVersionForP256() async throws {
        try await withTestApp { app in
            let creator = P256Participant()
            for (version, expected) in [(2, HTTPStatus.badRequest), (1, .created)] {
                let id = UUID()
                let counterparty = PublicKeySamples.counterparty
                let input = CreateProposeInput(
                    proposeId: id.uuidString, contentHash: "content-hash", creatorPublicKey: creator.publicKey,
                    creatorSignature: try creator.sign("proposed.\(id.uuidString)content-hash\(creator.publicKey)\(counterparty)2026-01-01T00:00:00Z"),
                    counterpartyPublicKeys: [counterparty], createdAt: "2026-01-01T00:00:00Z", signatureVersion: version
                )
                #expect(try await create(input, on: app) == expected)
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
