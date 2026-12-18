import CryptoKit
import Darwin
import Foundation
import os.log
import SwiftData

/// Append-only recovery journal for hosts and credentials.
///
/// The SQLite store is a cache; this journal is the part that survives a
/// foreign container rewriting the store. Every entry is one complete,
/// checksummed snapshot of the user's host list, written with O_APPEND and
/// fsync to a per-day JSONL file. Nothing here is ever rewritten or deleted
/// by the app. Secrets are deliberately absent — Keychain entries are keyed
/// by the UUIDs recorded here, so restoring a host with the same id reconnects
/// its saved password without ever copying it into a readable file.
enum BonkJournal {
    static let version = 1
    private static let logger = Logger(subsystem: "com.bonk.app", category: "Journal")
    private static let appendLock = NSLock()

    struct HostSnapshot: Codable, Sendable {
        let id: String
        let name: String
        let host: String
        let port: Int
        let username: String
        let authTypeRaw: String
        let sortOrder: Int
        let isFavorite: Bool
        let isSerial: Bool?
        let serialBaudRate: Int?
        let credentialID: String?
        let groupName: String?
        let customTag: String?
        let customTagColorHex: String?
    }

    struct CredentialSnapshot: Codable, Sendable {
        let id: String
        let name: String
        let typeRaw: String
        let username: String?
        let notes: String?
        let keyTypeRaw: String?
        let publicKey: String?
        let fingerprint: String?
        let isSecurityKey: Bool
    }

    struct Entry: Codable, Sendable {
        let version: Int
        let timestamp: String
        let hosts: [HostSnapshot]
        let credentials: [CredentialSnapshot]
        let checksum: String
    }

    private struct Payload: Codable {
        let version: Int
        let timestamp: String
        let hosts: [HostSnapshot]
        let credentials: [CredentialSnapshot]
    }

    private struct JournalError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static var journalDirectory: URL {
        BonkStore.productionURL.deletingLastPathComponent()
            .appendingPathComponent("Journal", isDirectory: true)
    }

    private static func currentFile(in directory: URL, now: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        return directory.appendingPathComponent("journal-\(formatter.string(from: now)).jsonl")
    }

    /// Pure encoding step: JSON with sorted keys, then SHA-256 over those
    /// exact bytes. Exposed so a test can prove a tampered entry is rejected.
    static func encodeEntry(
        hosts: [HostSnapshot], credentials: [CredentialSnapshot], now: Date = Date()
    ) throws -> String {
        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = Payload(
            version: version,
            timestamp: timestamp,
            hosts: hosts,
            credentials: credentials
        )
        let body = try encoder.encode(payload)
        let checksum = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let entry = Entry(
            version: version,
            timestamp: timestamp,
            hosts: hosts,
            credentials: credentials,
            checksum: checksum
        )
        let line = try encoder.encode(entry)
        return String(data: line, encoding: .utf8) ?? ""
    }

    /// Snapshot the live context and append one line. Never throws into the
    /// caller — journaling must not break a host edit.
    static func appendSnapshot(context: ModelContext, directory: URL = BonkJournal.journalDirectory) {
        appendLock.lock()
        defer { appendLock.unlock() }
        do {
            let hosts = try context.fetch(FetchDescriptor<HostItem>())
            let credentials = try context.fetch(FetchDescriptor<Credential>())
            let hostSnapshots = hosts.map { host in
                HostSnapshot(
                    id: host.id.uuidString,
                    name: host.name,
                    host: host.host,
                    port: host.port,
                    username: host.username,
                    authTypeRaw: host.authTypeRaw,
                    sortOrder: host.sortOrder,
                    isFavorite: host.isFavorite,
                    isSerial: host.isSerial,
                    serialBaudRate: host.serialBaudRate,
                    credentialID: host.credentialRef?.keychainID.uuidString,
                    groupName: host.groupRef?.name,
                    customTag: host.customTag,
                    customTagColorHex: host.customTagColorHex
                )
            }
            let credentialSnapshots = credentials.map { cred in
                CredentialSnapshot(
                    id: cred.keychainID.uuidString,
                    name: cred.name,
                    typeRaw: cred.typeRaw,
                    username: cred.username,
                    notes: cred.notes,
                    keyTypeRaw: cred.keyTypeRaw,
                    publicKey: cred.publicKey,
                    fingerprint: cred.fingerprint,
                    isSecurityKey: cred.isSecurityKey
                )
            }
            let line = try encodeEntry(hosts: hostSnapshots, credentials: credentialSnapshots)
            try append(line + "\n", in: directory)
        } catch {
            logger.error("Journal append failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Append-only, durable write: O_APPEND + fsync, mode 0600. Never rewrites
    /// an existing byte, so a crash mid-write can only damage the last line,
    /// which readers skip after the checksum fails.
    private static func append(_ line: String, in directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let url = currentFile(in: directory)
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw JournalError("open failed: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }
        let data = Data(line.utf8)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written <= 0 {
                    if errno == EINTR { continue }
                    throw JournalError("write failed: \(String(cString: strerror(errno)))")
                }
                offset += written
            }
        }
        guard Darwin.fsync(fd) == 0 else {
            throw JournalError("fsync failed: \(String(cString: strerror(errno)))")
        }
    }

    /// Newest entry that passes checksum verification. A tampered or truncated
    /// line is skipped, never treated as an empty-but-valid snapshot.
    static func latestValidEntry(in directory: URL = BonkJournal.journalDirectory) -> Entry? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: directory.path)
            .filter({ $0.hasPrefix("journal-") && $0.hasSuffix(".jsonl") })
            .sorted()
        else { return nil }
        var newest: Entry?
        let decoder = JSONDecoder()
        for file in files {
            guard let text = try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            else { continue }
            for line in text.split(separator: "\n") where !line.isEmpty {
                guard let data = line.data(using: .utf8),
                      let entry = try? decoder.decode(Entry.self, from: data),
                      entry.version == version,
                      isValid(entry)
                else { continue }
                newest = entry
            }
        }
        return newest
    }

    private static func isValid(_ entry: Entry) -> Bool {
        // Rebuild the exact canonical payload from the entry and compare
        // checksums. Sorted keys make this byte-for-byte stable.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = Payload(
            version: entry.version,
            timestamp: entry.timestamp,
            hosts: entry.hosts,
            credentials: entry.credentials
        )
        guard let body = try? encoder.encode(payload) else { return false }
        let expected = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        return expected == entry.checksum
    }

    /// Rebuild hosts/credentials only when the live store is empty but the
    /// journal has data. Reuses UUIDs so existing Keychain secrets still bind.
    /// Returns the number of restored hosts.
    @discardableResult
    static func restoreIfStoreEmpty(
        context: ModelContext,
        directory: URL = BonkJournal.journalDirectory
    ) -> Int {
        do {
            let hostCount = try context.fetchCount(FetchDescriptor<HostItem>())
            guard hostCount == 0,
                  let entry = latestValidEntry(in: directory),
                  !entry.hosts.isEmpty
            else { return 0 }
            let restored = try restore(entry: entry, into: context, onlyMissing: false)
            try context.save()
            logger.notice("Restored \(restored, privacy: .public) hosts from the append-only journal")
            return restored
        } catch {
            logger.error("Journal restore failed: \(error.localizedDescription, privacy: .public)")
            return 0
        }
    }

    /// Non-destructive merge: re-inserts only hosts whose UUID is not already
    /// in the live store, plus any credentials/groups they reference. Used by
    /// the user-initiated "restore missing hosts" action and by the recovery
    /// prompt when a partial loss leaves the list non-empty but incomplete.
    @discardableResult
    static func restoreMissing(
        context: ModelContext,
        directory: URL = BonkJournal.journalDirectory
    ) -> Int {
        do {
            guard let entry = latestValidEntry(in: directory), !entry.hosts.isEmpty else { return 0 }
            let restored = try restore(entry: entry, into: context, onlyMissing: true)
            guard restored > 0 else { return 0 }
            try context.save()
            logger.notice("Restored \(restored, privacy: .public) missing hosts from the append-only journal")
            return restored
        } catch {
            logger.error("Journal merge failed: \(error.localizedDescription, privacy: .public)")
            return 0
        }
    }

    private static func restore(
        entry: Entry, into context: ModelContext, onlyMissing: Bool
    ) throws -> Int {
        var credentialsByID: [String: Credential] = [:]
        for existing in try context.fetch(FetchDescriptor<Credential>()) {
            credentialsByID[existing.keychainID.uuidString] = existing
        }
        for snapshot in entry.credentials {
            guard let id = UUID(uuidString: snapshot.id),
                  credentialsByID[snapshot.id] == nil
            else { continue }
            let credential = Credential(
                name: snapshot.name,
                type: CredentialType(rawValue: snapshot.typeRaw) ?? .password,
                username: snapshot.username,
                notes: snapshot.notes
            )
            credential.keychainID = id
            credential.keyTypeRaw = snapshot.keyTypeRaw
            credential.publicKey = snapshot.publicKey
            credential.fingerprint = snapshot.fingerprint
            credential.isSecurityKey = snapshot.isSecurityKey
            context.insert(credential)
            credentialsByID[snapshot.id] = credential
        }

        var groupsByName: [String: HostGroup] = [:]
        for existing in try context.fetch(FetchDescriptor<HostGroup>()) {
            groupsByName[existing.name] = existing
        }
        var nextGroupOrder = (groupsByName.values.map(\.sortOrder).max() ?? -1) + 1

        let existingHostIDs: Set<String> = onlyMissing
            ? Set(try context.fetch(FetchDescriptor<HostItem>()).map(\.id.uuidString))
            : []

        var restored = 0
        for snapshot in entry.hosts {
            guard let id = UUID(uuidString: snapshot.id) else { continue }
            if onlyMissing, existingHostIDs.contains(snapshot.id) { continue }
            let host = HostItem(
                name: snapshot.name,
                host: snapshot.host,
                port: snapshot.port,
                username: snapshot.username,
                authType: AuthType(rawValue: snapshot.authTypeRaw) ?? .password
            )
            host.id = id
            host.sortOrder = snapshot.sortOrder
            host.isFavorite = snapshot.isFavorite
            host.isSerial = snapshot.isSerial
            host.serialBaudRate = snapshot.serialBaudRate
            host.customTag = snapshot.customTag
            host.customTagColorHex = snapshot.customTagColorHex
            if let credentialID = snapshot.credentialID {
                host.credentialRef = credentialsByID[credentialID]
            }
            if let groupName = snapshot.groupName, !groupName.isEmpty {
                if let existing = groupsByName[groupName] {
                    host.groupRef = existing
                } else {
                    let group = HostGroup(name: groupName, sortOrder: nextGroupOrder)
                    nextGroupOrder += 1
                    context.insert(group)
                    groupsByName[groupName] = group
                    host.groupRef = group
                }
            }
            context.insert(host)
            restored += 1
        }
        return restored
    }

    // MARK: - App wiring

    static let restoredHostsKey = "store_journal_restored_hosts"
    static let restoredAtKey = "store_journal_restored_at"

    /// Hosts restored during this launch (0 when nothing needed recovery).
    /// Read by the launch-time recovery prompt so it can tell the user that
    /// their list was rebuilt instead of silently changing under them.
    static nonisolated(unsafe) var lastRestoreCount = 0

    // Installed once from app launch on the main thread.
    private static nonisolated(unsafe) var saveObserver: NSObjectProtocol?
    private static nonisolated(unsafe) var periodicTimer: DispatchSourceTimer?

    /// Launch hook: recover from the journal if the store is empty, record a
    /// baseline entry, then keep appending after every save and periodically.
    /// Disabled in DEBUG where production is an in-memory store.
    static func recoverOnLaunch(container: ModelContainer) {
        #if DEBUG
            return
        #else
            lastRestoreCount = 0
            let context = ModelContext(container)
            let restored = restoreIfStoreEmpty(context: context)
            lastRestoreCount = restored
            if restored > 0 {
                UserDefaults.standard.set(restored, forKey: restoredHostsKey)
                UserDefaults.standard.set(ISO8601DateFormatter().string(from: Date()), forKey: restoredAtKey)
                logger.notice("Recovered \(restored, privacy: .public) hosts from the journal after an empty launch")
            }
            appendSnapshot(context: context)
            observeSaves(container: container)
            startPeriodicSnapshots(container: container)
        #endif
    }

    /// Append after every successful save on any context of the container.
    /// A save cannot loop here: appending only writes a file, never a context.
    private static func observeSaves(container: ModelContainer) {
        guard saveObserver == nil else { return }
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: nil,
            queue: OperationQueue.main
        ) { _ in
            let context = ModelContext(container)
            appendSnapshot(context: context)
        }
    }

    private static func startPeriodicSnapshots(container: ModelContainer, interval: TimeInterval = 600) {
        guard periodicTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler {
            let context = ModelContext(container)
            appendSnapshot(context: context)
        }
        timer.resume()
        periodicTimer = timer
    }

    /// Called on terminate so the last in-memory edits are on disk.
    static func appendSnapshotOnTerminate(container: ModelContainer) {
        #if DEBUG
            return
        #else
            appendSnapshot(context: ModelContext(container))
        #endif
    }
}
