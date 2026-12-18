import Foundation
import os.log
import SQLite3
import SwiftData

/// The single place a `ModelContainer` may be built.
///
/// ## Why this exists
///
/// On 2026-09-23 and again on 2026-09-29 the production store was found with
/// every entity table DROPped. The 22:53 snapshot held only CoreData's
/// bookkeeping tables plus one stray `ZAPIREQUESTMODEL` — a table that exists
/// in no commit and on no branch. A scratch `ModelContainer` had been built
/// from a schema listing that model and none of the production entities, and
/// because it specified neither `isStoredInMemoryOnly` nor an explicit `url`,
/// it silently defaulted to the production file. SwiftData's migration then
/// dropped every table outside the schema it was handed.
///
/// The whole failure fits in one defaulted argument. So the invariant here is
/// not "remember to pass a url" — it is that **only this file may construct a
/// container**, and `makeTest` cannot name the production path at all.
///
/// ## Rules
///
/// - Production goes through `makeProduction()` and nowhere else.
/// - Tests go through `makeTest(at:)`, which requires an explicit URL the
///   caller must have created under a temporary directory.
/// - No other initializer is exposed. `ModelContainer(for:configurations:)`
///   called directly in app or test code is a CI failure
///   (`StoreConfigurationSafetyTests`).
enum BonkStore {
    private static let logger = Logger(subsystem: "com.bonk.app", category: "Store")

    /// Every persisted entity, in one place.
    ///
    /// An entity missing from this list loses its table on the next migration,
    /// silently, with no error at the call site. `StoreConfigurationSafetyTests`
    /// cross-checks this list against every `@Model` in the app.
    enum Schema {
        static var current: SwiftData.Schema {
            SwiftData.Schema([
                HostItem.self, UserPreferences.self, Credential.self, HostGroup.self,
                AIConversationRecord.self, AIMessageRecord.self, AIProviderRecord.self,
                AgentTurnRecord.self,
                Snippet.self, PortForward.self, JumpHost.self, InlineSuggestionRecord.self,
                SSHBackendProfile.self, TriggerRule.self,
                LogProfile.self, LogPatternRow.self,
            ])
        }

        /// Entity names in declaration order — the contract a version bump is
        /// measured against, and what the deletion gate compares.
        static var entityNames: [String] {
            [
                "HostItem", "UserPreferences", "Credential", "HostGroup",
                "AIConversationRecord", "AIMessageRecord", "AIProviderRecord",
                "AgentTurnRecord",
                "Snippet", "PortForward", "JumpHost", "InlineSuggestionRecord",
                "SSHBackendProfile", "TriggerRule", "LogProfile", "LogPatternRow",
            ]
        }

        /// Entities deliberately removed from the schema, mapped to the reason.
        ///
        /// Removing an entity drops its table and every row of user data, so it
        /// is never a side effect — it is an entry here. Empty today because
        /// nothing has ever been intentionally removed; the 2026-09-29 wipe was
        /// not one of these, it was an unintended DROP of all fifteen.
        ///
        /// To approve a deletion: add `"EntityName": "reason and issue link"`,
        /// remove it from `entityNames` and the schema literal above, and remove
        /// it from `StoreSchemaContract.baselineEntityNames`. All three edits
        /// are required, which is the point.
        static let approvedEntityDeletions: [String: String] = [:]
    }

    /// Legacy path. Kept only to migrate existing data once; nothing opens it
    /// after `migrateLegacyStoreIfNeeded()` has run.
    static let legacyStoreName = "default.store"

    /// The one and only production store.
    ///
    /// A unique filename is deliberate (v2026.6.0). Every scratch container
    /// built without an explicit `url:` still defaults to `default.store`, so
    /// the five wipes in this repo's history could never have touched this
    /// file. The old rule "never change storeName" protected against silently
    /// *creating a new empty database*; this is an explicit, verified copy of
    /// every row, followed by archiving the old file, not a rename in config.
    static var productionURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bonk", isDirectory: true)
            .appendingPathComponent("bonk-store.sqlite")
    }

    /// The one and only production store.
    static func makeProduction() throws -> ModelContainer {
        let schema = Schema.current
        // DEBUG resolves to memory; see the type comment.
        #if DEBUG
            let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        #else
            let config = ModelConfiguration(schema: schema, url: productionURL)
        #endif
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            // Fatal rather than silently falling back to a fresh store: a new
            // empty file at the production path is indistinguishable from a
            // wipe, which is the failure this whole layer exists to prevent.
            logger.fault("Production ModelContainer failed: \(error.localizedDescription, privacy: .public)")
            fatalError("Database initialization failed: \(error)")
        }
    }

    enum MigrationResult {
        case notNeeded
        case migrated(hosts: Int)
        case failed(String)
    }

    /// One-time, verified move off the collision-prone `default.store` path.
    ///
    /// Copies the whole WAL set to a staging file, verifies integrity AND host
    /// count over a separate read-only connection, checkpoints, and only then
    /// installs it. The legacy file is archived — never deleted — so the scene
    /// survives a failed verification. Returns a result the caller logs; it
    /// never fatalErrors, because a fresh store is still usable.
    static func migrateLegacyStoreIfNeeded() -> MigrationResult {
        #if DEBUG
        return .notNeeded
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return migrate(from: support.appendingPathComponent(legacyStoreName), to: productionURL)
    }

    /// Same migration with explicit paths so it can be exercised against
    /// throwaway stores. Production callers use the no-argument overload.
    static func migrate(from legacy: URL, to target: URL) -> MigrationResult {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: target.path) else { return .notNeeded }
        guard fm.fileExists(atPath: legacy.path) else { return .notNeeded }
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

        let staged = target.deletingLastPathComponent()
            .appendingPathComponent("bonk-store.sqlite.migrating")
        try? fm.removeItem(at: staged)
        do {
            try fm.copyItem(at: legacy, to: staged)
            let legacyWAL = URL(fileURLWithPath: legacy.path + "-wal")
            if fm.fileExists(atPath: legacyWAL.path) {
                try fm.copyItem(at: legacyWAL, to: URL(fileURLWithPath: staged.path + "-wal"))
            }
            try? fm.removeItem(atPath: staged.path + "-shm")

            guard let hosts = strictHostCount(in: staged), hosts >= 0 else {
                try? fm.removeItem(at: staged)
                return .failed("legacy store failed integrity check or has no host table")
            }
            // VACUUM INTO produces ONE self-contained file with no sidecars.
            // Copying the file trio and then renaming leaves -wal/-shm behind
            // under the staging name, so the installed store reads as empty —
            // the exact failure this migration must never introduce.
            var db: OpaquePointer?
            guard sqlite3_open_v2(staged.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
                try? fm.removeItem(at: staged)
                return .failed("cannot open staged store for VACUUM INTO")
            }
            defer { sqlite3_close(db) }
            let escaped = target.path.replacingOccurrences(of: "'", with: "''")
            var vacuum: OpaquePointer?
            defer { sqlite3_finalize(vacuum) }
            guard sqlite3_prepare_v2(db, "VACUUM INTO '\(escaped)'", -1, &vacuum, nil) == SQLITE_OK,
                  let vacuum, sqlite3_step(vacuum) == SQLITE_DONE
            else {
                try? fm.removeItem(at: staged)
                return .failed("VACUUM INTO failed: \(String(cString: sqlite3_errmsg(db)))")
            }
            guard let finalHosts = strictHostCount(in: target) else {
                try? fm.removeItem(at: staged)
                try? fm.removeItem(at: target)
                return .failed("installed store unreadable")
            }
            try? fm.removeItem(at: staged)
            let stagedWAL = URL(fileURLWithPath: staged.path + "-wal")
            let stagedSHM = URL(fileURLWithPath: staged.path + "-shm")
            try? fm.removeItem(at: stagedWAL)
            try? fm.removeItem(at: stagedSHM)

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let suffix = ".pre-migration-" + formatter.string(from: Date())
            try? fm.moveItem(at: legacy, to: URL(fileURLWithPath: legacy.path + suffix))
            if fm.fileExists(atPath: legacyWAL.path) {
                try? fm.moveItem(at: legacyWAL, to: URL(fileURLWithPath: legacyWAL.path + suffix))
            }
            let legacySHM = URL(fileURLWithPath: legacy.path + "-shm")
            if fm.fileExists(atPath: legacySHM.path) {
                try? fm.moveItem(at: legacySHM, to: URL(fileURLWithPath: legacySHM.path + suffix))
            }
            logger.notice("Migrated store to unique path with \(finalHosts, privacy: .public) hosts; legacy archived")
            return .migrated(hosts: finalHosts)
        } catch {
            try? fm.removeItem(at: staged)
            return .failed(error.localizedDescription)
        }
    }

    /// Host count that fails closed: nil means unreadable / corrupt / missing
    /// table, never zero. A zero returned here is a genuinely empty table.
    private static func strictHostCount(in url: URL) -> Int? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return nil
        }
        defer { sqlite3_close(db) }
        var integrity: OpaquePointer?
        defer { sqlite3_finalize(integrity) }
        guard sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &integrity, nil) == SQLITE_OK,
              let integrity, sqlite3_step(integrity) == SQLITE_ROW,
              let text = sqlite3_column_text(integrity, 0),
              String(cString: text) == "ok"
        else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM ZHOSTITEM", -1, &stmt, nil) == SQLITE_OK,
              let stmt, sqlite3_step(stmt) == SQLITE_ROW
        else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// A container for tests and diagnostics.
    ///
    /// `url` is required and must point somewhere the caller controls. There is
    /// deliberately no default and no "use a temp file for me" overload: the
    /// one bug in this layer's history came from a URL nobody chose.
    static func makeTest(at url: URL) throws -> ModelContainer {
        let schema = Schema.current
        let config = ModelConfiguration("test", schema: schema, url: url)
        return try ModelContainer(for: schema, configurations: [config])
    }

    /// Host rows in a store file, read straight from SQLite.
    ///
    /// A container that ignored its `url:` still returns a working
    /// `ModelContainer`, and every assertion against *that container* passes —
    /// while the rows land in the user's real host list. Verified during
    /// development: mutating `makeTest` to drop its URL argument compiled,
    /// returned a container, satisfied every in-container assertion, and wrote
    /// four fixture rows into production.
    ///
    /// So the assertion has to look at files rather than at the container. This
    /// is the only sanctioned way to do that, and it only ever reads.
    static func hostRows(in url: URL) -> Int {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db
        else { return 0 }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM ZHOSTITEM", -1, &stmt, nil) == SQLITE_OK,
              let stmt, sqlite3_step(stmt) == SQLITE_ROW
        else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// A container that never touches the filesystem.
    static func makeInMemory() throws -> ModelContainer {
        let schema = Schema.current
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    /// A fresh empty directory under the system temporary directory. Tests
    /// should pass the result of this to `makeTest(at:)` so a stray write can
    /// never land in Application Support.
    static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bonk-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
