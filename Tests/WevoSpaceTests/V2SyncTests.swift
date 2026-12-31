@testable import WevoSpace
import VaporTesting
import Testing
import Fluent
import Foundation

/// v2 records received from a peer, verified with the real verifier.
@Suite("v2 Sync Tests", .serialized)
struct V2SyncTests {
    private let vectors = SharedV2Vectors.shared
    private let creator = MLDSA65Participant()
    private let signer = MLDSA65Participant()
    private let id = UUID()
    private let time = "2026-01-02T03:04:05.678Z"

    private func upsert(_ propose: Propose, on app: Application) async throws {
        try await SyncService.upsertPropose(try ProposeResponse(from: propose), on: app.db, logger: app.logger)
    }

    private func upsert(_ propose: SharedV2Vectors.Propose, on app: Application) async throws {
        try await upsert(try propose.stored(), on: app)
    }

    private func load(on app: Application) async throws -> Propose? {
        try await Propose.query(on: app.db).with(\.$counterparties).first()
    }

    /// A correctly signed record without transitions.
    private func record(
        counterparties: [String]? = nil, createdAt: String = "2026-01-01T00:00:00.000Z"
    ) throws -> Propose {
        let keys = counterparties ?? [signer.publicKey]
        let propose = Propose(id: id, contentHash: String(repeating: "ab", count: 32), creatorPublicKey: creator.publicKey,
                              creatorSignature: "", createdAt: createdAt, signatureVersion: 2)
        propose.$counterparties.value = keys.map { ProposeCounterparty(proposeID: id, publicKey: $0) }
        propose.creatorSignature = try creator.sign(try propose.signedMessages().proposed)
        return propose
    }

    /// Adds every signature that the creator and the first counterparty can make.
    private func addTransitions(to propose: Propose) throws {
        let timestamp = time
        let messages = try propose.signedMessages()
        func sign(_ transition: SignedTransition, _ participant: MLDSA65Participant) throws -> String {
            try participant.sign(try messages.transition(transition, signer: participant.publicKey, timestamp: timestamp))
        }
        propose.honorCreatorSignature = try sign(.honored, creator)
        propose.honorCreatorTimestamp = timestamp
        propose.partCreatorSignature = try sign(.parted, creator)
        propose.partCreatorTimestamp = timestamp
        propose.creatorDissolveSignature = try sign(.dissolved, creator)
        propose.creatorDissolveTimestamp = timestamp

        let counterparty = try #require(propose.counterparties.first)
        counterparty.signSignature = try sign(.signed, signer)
        counterparty.signTimestamp = timestamp
        counterparty.honorSignature = try sign(.honored, signer)
        counterparty.honorTimestamp = timestamp
        counterparty.partSignature = try sign(.parted, signer)
        counterparty.partTimestamp = timestamp
        counterparty.dissolveSignature = try sign(.dissolved, signer)
        counterparty.dissolveTimestamp = timestamp
    }

    private func transitionSignatures(of propose: Propose) -> [String] {
        let counterparties = propose.counterparties.flatMap {
            [$0.signSignature, $0.honorSignature, $0.partSignature, $0.dissolveSignature]
        }
        let creator = [propose.honorCreatorSignature, propose.partCreatorSignature, propose.creatorDissolveSignature]
        return (creator + counterparties).compactMap { $0 }
    }

    // MARK: - Shared vectors

    @Test("The shared proposes are stored, and the rejected ones are not")
    func sharedVectors() async throws {
        try await withTestApp { app in
            // A peer sends the ID as a UUID, so its spelling cannot be wrong here.
            for rejected in vectors.rejectedProposes where rejected.replace.proposeId == nil {
                try await upsert(rejected.apply(to: vectors.proposes[0]), on: app)
                #expect(try await Propose.query(on: app.db).count() == 0, "\(rejected.name)")
            }
            for time in vectors.rejectedTimes {
                var propose = vectors.proposes[0]
                propose.createdAt = time.value
                propose.signature = time.createdAtSignature
                try await upsert(propose, on: app)
                #expect(try await Propose.query(on: app.db).count() == 0, "\(time.name)")
            }

            for propose in vectors.proposes { try await upsert(propose, on: app) }
            #expect(try await Propose.query(on: app.db).filter(\.$signatureVersion == 2).count() == 2)
        }
    }

    // MARK: - Transitions

    @Test("Every signature is adopted, for a new and for a stored record", arguments: [false, true])
    func adoptsSignatures(alreadyStored: Bool) async throws {
        try await withTestApp { app in
            if alreadyStored { try await upsert(try record(), on: app) }
            let incoming = try record()
            try addTransitions(to: incoming)
            try await upsert(incoming, on: app)

            let stored = try #require(try await load(on: app))
            #expect(transitionSignatures(of: stored).count == 7)
            #expect(transitionSignatures(of: stored) == transitionSignatures(of: incoming))
        }
    }

    @Test("Signatures made for another proposal are not adopted", arguments: [false, true])
    func rejectsSignaturesOfAnotherProposal(alreadyStored: Bool) async throws {
        try await withTestApp { app in
            let base = try record()
            let incoming = try record(createdAt: "2026-01-01T00:00:00.001Z")
            try addTransitions(to: incoming)
            incoming.createdAt = base.createdAt
            incoming.creatorSignature = base.creatorSignature

            if alreadyStored { try await upsert(base, on: app) }
            try await upsert(incoming, on: app)
            let stored = try #require(try await load(on: app))
            #expect(transitionSignatures(of: stored).isEmpty)
            #expect(stored.proposeStatus == .proposed)
        }
    }

    @Test("Shared signatures with a rejected time are not adopted, and the accepted one is", arguments: [false, true])
    func rejectsTimes(alreadyStored: Bool) async throws {
        let accepted = vectors.transitions[0]  // "signed", by the only counterparty
        let propose = try vectors.propose(named: accepted.propose)
        let cases = vectors.rejectedTimes.map { ($0.value, $0.timestampSignature, false) }
            + [(accepted.timestamp, accepted.signature, true)]

        for (timestamp, signature, isAdopted) in cases {
            try await withTestApp { app in
                if alreadyStored { try await upsert(propose, on: app) }
                let incoming = try propose.stored()
                incoming.counterparties[0].signSignature = signature
                incoming.counterparties[0].signTimestamp = timestamp
                try await upsert(incoming, on: app)
                let stored = try #require(try await load(on: app))
                #expect(stored.proposeStatus == (isAdopted ? .signed : .proposed), "\(timestamp)")
            }
        }
    }

    // MARK: - Merging into a stored record

    @Test("A record of another proposal is not merged")
    func rejectsAnotherProposal() async throws {
        try await withTestApp { app in
            try await upsert(try record(), on: app)

            // The signatures are valid for the stored proposal, so only the comparison rejects them.
            func incoming() throws -> Propose {
                let propose = try record()
                try addTransitions(to: propose)
                return propose
            }
            let otherTime = try incoming()
            otherTime.createdAt = "2026-01-01T00:00:00.001Z"
            let invalidTime = try incoming()
            invalidTime.createdAt = "2026-01-01T00:00:00Z"
            let otherVersion = try incoming()
            otherVersion.signatureVersion = 1
            let extraCounterparty = try incoming()
            extraCounterparty.$counterparties.value?.append(
                ProposeCounterparty(proposeID: id, publicKey: MLDSA65Participant().publicKey))

            for propose in [otherTime, invalidTime, otherVersion, extraCounterparty] {
                try await upsert(propose, on: app)
                let stored = try #require(try await load(on: app))
                #expect(transitionSignatures(of: stored).isEmpty)
            }

            try await upsert(try incoming(), on: app)
            let stored = try #require(try await load(on: app))
            #expect(transitionSignatures(of: stored).count == 7)
        }
    }

    @Test("Another signature for the same act is neither adopted nor counted as a change")
    func keepsLocalSignatures() async throws {
        try await withTestApp { app in
            let first = try record()
            try addTransitions(to: first)
            try await upsert(first, on: app)
            let before = try #require(try await load(on: app))

            let second = try record()
            try addTransitions(to: second)
            #expect(second.creatorSignature != first.creatorSignature)  // signing is randomized
            try await upsert(second, on: app)

            let after = try #require(try await load(on: app))
            #expect(transitionSignatures(of: after) == transitionSignatures(of: first))
            #expect(after.creatorSignature == first.creatorSignature)
            #expect(after.updatedAt == before.updatedAt)
        }
    }

    @Test("A stored record of an unknown version is left alone and does not stop the others")
    func unknownStoredVersion() async throws {
        try await withTestApp { app in
            let future = Propose(id: UUID(), contentHash: "hash", creatorPublicKey: "key", creatorSignature: "signature",
                                 createdAt: time, signatureVersion: 3)
            try await future.save(on: app.db)
            future.$counterparties.value = []

            for propose in [future, try record()] { try await upsert(propose, on: app) }
            #expect(try await Propose.query(on: app.db).count() == 2)
        }
    }
}
