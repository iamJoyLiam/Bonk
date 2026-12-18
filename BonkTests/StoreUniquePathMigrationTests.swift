import Foundation
import SwiftData
import Testing
@testable import Bonk

/// The 2026-12-18 wipe happened because a scratch container with a foreign
/// schema defaulted to `default.store`. Production now lives at a unique path;
/// these tests pin the one-time migration that moves existing data there
/// without ever dropping a row.
@Suite("Unique Store Path Migration")
struct StoreUniquePathMigrationTests {
    private static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bonk-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func writeLegacyStore(at url: URL, hosts: Int) throws {
        let container = try BonkStore.makeTest(at: url)
        let context = ModelContext(container)
        for index in 0..<hosts {
            context.insert(HostItem(
                name: "host-\(index)",
                host: "192.0.2.\(index + 1)",
                port: 22,
                username: "root",
                authType: .password
            ))
        }
        try context.save()
    }

    @Test("All hosts survive migration to the unique path")
    func hostsSurviveMigration() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("default.store")
        let target = root.appendingPathComponent("bonk-store.sqlite")
        try Self.writeLegacyStore(at: legacy, hosts: 5)

        switch BonkStore.migrate(from: legacy, to: target) {
        case .migrated(let hosts):
            #expect(hosts == 5)
        case .failed(let why):
            Issue.record("migration failed: \(why)")
        case .notNeeded:
            Issue.record("migration was skipped")
        }
        #expect(BonkStore.hostRows(in: target) == 5)
        #expect(FileManager.default.fileExists(atPath: legacy.path) == false,
                "legacy file must be archived, not silently deleted or left as a collision target")
    }

    @Test("A corrupt legacy store is never installed")
    func corruptLegacyIsRejected() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("default.store")
        let target = root.appendingPathComponent("bonk-store.sqlite")
        try Data("not a database".utf8).write(to: legacy)

        switch BonkStore.migrate(from: legacy, to: target) {
        case .failed:
            break
        default:
            Issue.record("corrupt store must fail migration")
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("An existing production store is left untouched")
    func existingTargetIsNotOverwritten() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("default.store")
        let target = root.appendingPathComponent("bonk-store.sqlite")
        try Self.writeLegacyStore(at: legacy, hosts: 3)
        try Self.writeLegacyStore(at: target, hosts: 1)

        if case .notNeeded = BonkStore.migrate(from: legacy, to: target) {} else {
            Issue.record("existing target must short-circuit migration")
        }
        #expect(BonkStore.hostRows(in: target) == 1)
    }
}
