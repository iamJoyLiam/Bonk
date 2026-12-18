import Foundation
import SwiftData
import Testing
@testable import Bonk

/// Covers the automatic recovery that runs after a wipe is detected.
///
/// On 2026-09-23 and again on 2026-09-29 the production store was found
/// emptied. Both times `StoreHealthGuard` froze the scene and refused to
/// restore, on the stated grounds that restoring "would overwrite the crime
/// scene" — but the scene is copied into its own `INCIDENT-*` directory
/// first, so that refusal is what turned a recoverable event into the loss of
/// every host. Recovery is now automatic; these tests pin the rule that makes
/// it safe, which is that only a snapshot that is BOTH intact and non-empty
/// may be promoted.
///
/// Without the "non-empty" rule, a wipe that happens to also produce an empty
/// snapshot would be silently promoted over good history.
///
/// All fixtures live in throwaway directories. No test reads or writes the
/// live store.
@Suite("Store Restore Recovery")
struct StoreRestoreRecoveryTests {
    private static let productionSchema = Schema([
        HostItem.self, UserPreferences.self, Credential.self, HostGroup.self,
        AIConversationRecord.self, AIMessageRecord.self, AIProviderRecord.self,
        Snippet.self, PortForward.self, JumpHost.self, InlineSuggestionRecord.self,
        SSHBackendProfile.self, TriggerRule.self,
        LogProfile.self, LogPatternRow.self,
    ])

    private static func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bonk-restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes a real, valid SwiftData store at `<root>/<day>/default.store`
    /// holding `hosts` host rows — the same shape a daily snapshot has.
    @discardableResult
    private static func writeSnapshot(in root: URL, day: String, hosts: Int) throws -> URL {
        let dayDir = root.appendingPathComponent(day)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
        let storeURL = dayDir.appendingPathComponent("default.store")
        let config = ModelConfiguration("snapshot", schema: productionSchema, url: storeURL)
        let container = try ModelContainer(for: productionSchema, configurations: [config])
        if hosts > 0 {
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
        return storeURL
    }

    /// Newest-first ordering is the whole point: a fresher snapshot with data
    /// must win over an older one.
    @Test("Newest snapshot holding data is chosen")
    func newestWithDataWins() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeSnapshot(in: root, day: "20260901", hosts: 3)
        let expected = try Self.writeSnapshot(in: root, day: "20260905", hosts: 7)

        let chosen = StoreBackupManager.newestRestorableSnapshot(in: root)
        #expect(chosen == expected)
    }

    /// The dangerous case: the newest snapshot is itself empty. Promoting it
    /// would overwrite nothing useful and leave production empty, so the
    /// search must fall through to the newest snapshot that has hosts.
    @Test("An empty newer snapshot is skipped in favour of an older populated one")
    func emptyNewerSnapshotIsSkipped() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = try Self.writeSnapshot(in: root, day: "20260901", hosts: 5)
        _ = try Self.writeSnapshot(in: root, day: "20260909", hosts: 0)

        let chosen = StoreBackupManager.newestRestorableSnapshot(in: root)
        #expect(chosen == good, "promoting the empty snapshot would have destroyed the only copy")
    }

    /// A truncated or garbage file must never be promoted, even when it is the
    /// newest — that is how a recoverable incident becomes permanent loss.
    @Test("A corrupt snapshot is skipped")
    func corruptSnapshotIsSkipped() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = try Self.writeSnapshot(in: root, day: "20260901", hosts: 4)

        let corruptDir = root.appendingPathComponent("20260909")
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("not a sqlite database at all".utf8)
            .write(to: corruptDir.appendingPathComponent("default.store"))

        #expect(StoreBackupManager.newestRestorableSnapshot(in: root) == good)
    }

    /// Nothing qualifies: the caller must be able to tell "no restore" from
    /// "restored", so it can leave the live store alone and say so.
    @Test("No snapshot qualifies when every candidate is empty")
    func noQualifyingSnapshotReturnsNil() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeSnapshot(in: root, day: "20260901", hosts: 0)
        try Self.writeSnapshot(in: root, day: "20260902", hosts: 0)

        #expect(StoreBackupManager.newestRestorableSnapshot(in: root) == nil)
    }

    @Test("A missing backup directory returns nil")
    func missingDirectoryReturnsNil() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(StoreBackupManager.newestRestorableSnapshot(
            in: root.appendingPathComponent("does-not-exist")
        ) == nil)
    }

    /// Frozen incident scenes and archived wiped state live in the same
    /// directory. Neither is restorable history, and promoting either would
    /// resurrect the damage the guard just captured.
    @Test("Incident and archived directories are never promoted")
    func incidentAndArchivedDirectoriesAreIgnored() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = try Self.writeSnapshot(in: root, day: "20260901", hosts: 6)
        // Both sort after "20260901" and both hold data, so a prefix check that
        // regressed would pick one of them.
        _ = try Self.writeSnapshot(in: root, day: "INCIDENT-20260929-225359", hosts: 9)
        _ = try Self.writeSnapshot(in: root, day: "RESTORED-FROM-20260929-231156", hosts: 9)

        #expect(StoreBackupManager.newestRestorableSnapshot(in: root) == good)
    }

    /// Regression for the 2026-12-18 failure: six `INCIDENT-*` dirs and one
    /// `RESTORED-*` dir filled the keep-7 budget, so each freshly written daily
    /// snapshot was pruned immediately and the wipe guard had nothing to
    /// restore. Incident dirs must never count as history.
    @Test("Incident and archived dirs do not consume the snapshot retention budget")
    func incidentDirsDoNotPruneDailySnapshots() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["INCIDENT-20260929-225359", "INCIDENT-20261218-014931",
                     "RESTORED-FROM-20260929-231156"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for day in ["20261215", "20261216", "20261217"] {
            try Self.writeSnapshot(in: root, day: day, hosts: 2)
        }
        let pruned = StoreBackupManager.dailyDirectoriesToPrune(in: root)
        #expect(pruned.isEmpty, "only incident dirs exist alongside fresh daily snapshots — nothing should be pruned")
        #expect(StoreBackupManager.hasDailySnapshot(in: root))
    }

    @Test("Only the oldest daily snapshots beyond retention are pruned")
    func oldestDailySnapshotsArePruned() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for day in ["20261201", "20261202", "20261203", "20261204"] {
            try Self.writeSnapshot(in: root, day: day, hosts: 1)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("INCIDENT-20261218-014931"), withIntermediateDirectories: true)
        #expect(StoreBackupManager.dailyDirectoriesToPrune(in: root, keep: 2) == ["20261201", "20261202"])
    }

    @Test("Incident dirs alone are not considered existing backups")
    func incidentDirsAreNotBackups() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("INCIDENT-20261218-014931"), withIntermediateDirectories: true)
        #expect(!StoreBackupManager.hasDailySnapshot(in: root))
    }

    @Test("Default retention keeps the last 30 daily snapshots")
    func defaultRetentionKeepsThirtyDays() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var days: [String] = []
        for index in 0..<31 {
            let day = String(format: "202610%02d", index + 1)
            days.append(day)
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(day), withIntermediateDirectories: true
            )
        }
        let pruned = StoreBackupManager.dailyDirectoriesToPrune(in: root)
        #expect(pruned == [days[0]])
    }

    @Test("A snapshot must hold the expected host count to be accepted")
    func snapshotHostCountMustMatch() throws {
        let root = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try Self.writeSnapshot(in: root, day: "20261218", hosts: 3)
        #expect(StoreBackupManager.snapshotIsAcceptable(at: snapshot.path, expectedHosts: 3))
        #expect(!StoreBackupManager.snapshotIsAcceptable(at: snapshot.path, expectedHosts: 4))
    }
}
