@testable import WevoSpace
import VaporTesting
import Fluent
import FluentSQLiteDriver

/// Runs a test against an in-memory database, with the public and the sync endpoints mounted.
/// The sync endpoints expect `testSyncSecret`.
func withTestApp(_ test: (Application) async throws -> Void) async throws {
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
        try app.grouped("v1").register(collection: ProposeController())
        try app.grouped("v1").register(collection: SyncController(syncSecret: testSyncSecret))
        try await test(app)
    } catch {
        try await app.asyncShutdown()
        throw error
    }
    try await app.asyncShutdown()
}

let testSyncSecret = "test-sync-secret"
