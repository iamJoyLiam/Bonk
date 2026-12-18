import Foundation
import SwiftData
import Testing
@testable import Bonk

@Suite("Append-only recovery journal")
struct BonkJournalTests {
    private static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bonk-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func makeSeededStore(hosts: Int = 2) throws -> ModelContainer {
        let container = try BonkStore.makeInMemory()
        let context = ModelContext(container)
        let group = HostGroup(name: "prod")
        context.insert(group)
        let credential = Credential(name: "通用", type: .password, username: "root", notes: "shared")
        context.insert(credential)
        for index in 0..<hosts {
            let host = HostItem(
                name: "host-\(index)",
                host: "192.0.2.\(index + 1)",
                port: 2222 + index,
                username: "root",
                authType: .password,
                groupRef: group,
                credentialRef: credential
            )
            host.customTag = "tag-\(index)"
            context.insert(host)
        }
        try context.save()
        return container
    }

    @Test("Appended snapshot round-trips through checksum verification")
    func appendAndReadLatestEntry() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = try Self.makeSeededStore()
        let context = ModelContext(container)

        BonkJournal.appendSnapshot(context: context, directory: dir)

        let entry = BonkJournal.latestValidEntry(in: dir)
        let hosts = try #require(entry?.hosts)
        #expect(hosts.count == 2)
        #expect(entry?.credentials.count == 1)
        #expect(Set(hosts.map(\.port)) == [2222, 2223])
        #expect(hosts.allSatisfy { $0.groupName == "prod" })
        #expect(hosts.allSatisfy { $0.credentialID != nil })
    }

    @Test("Tampered entry is rejected and the previous valid entry wins")
    func tamperedEntryIsRejected() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = try Self.makeSeededStore(hosts: 1)
        let context = ModelContext(container)

        BonkJournal.appendSnapshot(context: context, directory: dir)
        let first = BonkJournal.latestValidEntry(in: dir)
        #expect(first?.hosts.first?.name == "host-0")

        // Second entry with a different host name, then rewrite the file's last
        // line so the payload no longer matches its checksum.
        let host = try context.fetch(FetchDescriptor<HostItem>())[0]
        host.name = "renamed"
        try context.save()
        BonkJournal.appendSnapshot(context: context, directory: dir)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
        #expect(files.count == 1)
        let file = files[0]
        var lines = try String(contentsOf: file, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        #expect(lines.count == 2)
        lines[1] = lines[1].replacingOccurrences(of: "renamed", with: "evil")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

        let latest = BonkJournal.latestValidEntry(in: dir)
        #expect(latest?.hosts.first?.name == "host-0",
                "a line whose payload was altered must fail its checksum")
    }

    @Test("Truncated trailing line is skipped, not treated as an empty snapshot")
    func truncatedLineIsSkipped() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = try Self.makeSeededStore(hosts: 1)
        BonkJournal.appendSnapshot(context: ModelContext(container), directory: dir)

        let file = try #require(
            try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "jsonl" }
        )
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"version\":1,\"timestamp\":\"trunc".utf8))
        try handle.close()

        let latest = BonkJournal.latestValidEntry(in: dir)
        #expect(latest?.hosts.count == 1)
    }

    @Test("Restore rebuilds hosts, credentials and groups with the same UUIDs")
    func restoreRebuildsEmptyStore() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try Self.makeSeededStore(hosts: 2)
        let sourceContext = ModelContext(source)
        let originalHosts = try sourceContext.fetch(FetchDescriptor<HostItem>())
        let originalCredential = try #require(try sourceContext.fetch(FetchDescriptor<Credential>()).first)
        BonkJournal.appendSnapshot(context: sourceContext, directory: dir)

        let target = try BonkStore.makeInMemory()
        let targetContext = ModelContext(target)
        let restored = BonkJournal.restoreIfStoreEmpty(context: targetContext, directory: dir)

        #expect(restored == 2)
        let hosts = try targetContext.fetch(FetchDescriptor<HostItem>())
        #expect(Set(hosts.map(\.id)) == Set(originalHosts.map(\.id)))
        #expect(Set(hosts.map(\.name)) == Set(originalHosts.map(\.name)))
        let credential = try #require(try targetContext.fetch(FetchDescriptor<Credential>()).first)
        #expect(credential.keychainID == originalCredential.keychainID)
        #expect(credential.name == "通用")
        #expect(credential.username == "root")
        let groups = try targetContext.fetch(FetchDescriptor<HostGroup>())
        #expect(groups.map(\.name) == ["prod"])
        #expect(hosts.allSatisfy { $0.credentialRef?.keychainID == originalCredential.keychainID })
        #expect(hosts.allSatisfy { $0.groupRef?.name == "prod" })
    }

    @Test("Restore is a no-op when the store already has hosts")
    func restoreSkipsNonEmptyStore() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try Self.makeSeededStore(hosts: 2)
        BonkJournal.appendSnapshot(context: ModelContext(source), directory: dir)

        let target = try Self.makeSeededStore(hosts: 1)
        let targetContext = ModelContext(target)
        let restored = BonkJournal.restoreIfStoreEmpty(context: targetContext, directory: dir)

        #expect(restored == 0)
        #expect(try targetContext.fetchCount(FetchDescriptor<HostItem>()) == 1)
    }

    @Test("No journal entry restores nothing")
    func emptyJournalRestoresNothing() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try BonkStore.makeInMemory()
        let context = ModelContext(target)
        #expect(BonkJournal.restoreIfStoreEmpty(context: context, directory: dir) == 0)
    }

    @Test("Merge restores only missing hosts and keeps existing ones untouched")
    func restoreMissingMergesOnlyMissing() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try Self.makeSeededStore(hosts: 2)
        let sourceContext = ModelContext(source)
        let originalHosts = try sourceContext.fetch(FetchDescriptor<HostItem>())
        BonkJournal.appendSnapshot(context: sourceContext, directory: dir)

        let target = try BonkStore.makeInMemory()
        let targetContext = ModelContext(target)
        let kept = HostItem(name: "kept", host: "192.0.2.99", port: 22, username: "root", authType: .password)
        kept.id = originalHosts[0].id
        targetContext.insert(kept)
        try targetContext.save()

        let restored = BonkJournal.restoreMissing(context: targetContext, directory: dir)
        #expect(restored == 1)
        let hosts = try targetContext.fetch(FetchDescriptor<HostItem>())
        #expect(hosts.count == 2)
        #expect(Set(hosts.map(\.id)) == Set(originalHosts.map(\.id)))
        #expect(hosts.first(where: { $0.id == originalHosts[0].id })?.name == "kept")
    }
}
