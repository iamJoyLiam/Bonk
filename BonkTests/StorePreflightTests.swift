import Foundation
import SQLite3
import SwiftData
import Testing
@testable import Bonk

/// The preflight runs before any container opens: a store whose entity tables
/// are missing (the signature of a foreign schema migration) must be detected
/// from `sqlite_master` alone, never handed to SwiftData.
@Suite("Store schema preflight")
struct StorePreflightTests {
    private static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bonk-preflight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func exec(_ sql: String, at url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw NSError(domain: "preflight-test", code: 1)
        }
        defer { sqlite3_close(db) }
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let message = err.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(err)
            throw NSError(domain: "preflight-test", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    @Test("A healthy production store has no missing entity tables")
    func healthyStorePassesPreflight() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bonk-store.sqlite")
        let container = try BonkStore.makeTest(at: url)
        let context = ModelContext(container)
        context.insert(HostItem(name: "h", host: "192.0.2.1", port: 22, username: "root", authType: .password))
        try context.save()

        #expect(StoreHealthGuard.missingEntityTables(at: url) == [])
    }

    @Test("A foreign-schema store is caught before the container can open it")
    func foreignSchemaIsDetected() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("default.store")
        try Self.exec("CREATE TABLE ZAPIREQUESTMODEL (Z_PK INTEGER PRIMARY KEY, ZMAIL TEXT);", at: url)

        let missing = try #require(StoreHealthGuard.missingEntityTables(at: url))
        #expect(missing.count == BonkStore.Schema.entityNames.count)
        #expect(missing.contains("ZHOSTITEM"))
        #expect(missing.contains("ZCREDENTIAL"))
    }

    @Test("A store missing one entity table is flagged")
    func missingSingleTableIsFlagged() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bonk-store.sqlite")
        let container = try BonkStore.makeTest(at: url)
        _ = ModelContext(container)
        try Self.exec("DROP TABLE ZHOSTITEM;", at: url)

        let missing = try #require(StoreHealthGuard.missingEntityTables(at: url))
        #expect(missing == ["ZHOSTITEM"])
    }

    @Test("An unreadable file is never treated as healthy or empty")
    func corruptFileIsUnreadable() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bonk-store.sqlite")
        try Data("not a database".utf8).write(to: url)

        #expect(StoreHealthGuard.missingEntityTables(at: url) == nil)
    }

    @Test("A missing store file is a fresh install, not a failure")
    func missingFileIsFreshInstall() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bonk-store.sqlite")
        #expect(StoreHealthGuard.missingEntityTables(at: url) == [])
    }
}
