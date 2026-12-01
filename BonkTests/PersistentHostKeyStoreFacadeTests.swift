import Foundation
import Testing
@testable import Bonk

/// The native/SFTP store must be a view of the one canonical trust store.
///
/// Two authorities were what let a pin be correct in one place and stale in the
/// other. These gates drive the production facade against a throwaway canonical
/// store, so a regression back to an independent UserDefaults map is visible as
/// a missing pin here rather than as a mismatched connection later.
@Suite("PersistentHostKeyStore is a facade over the canonical store")
struct PersistentHostKeyStoreFacadeTests {
    private static let host = "facade.test"
    private static let port: UInt16 = 22

    private struct Fixture {
        let directory: URL
        let canonical: CanonicalHostKeyStore
        let store: PersistentHostKeyStore

        init(label: String) throws {
            directory = try HostKeyFixtureSupport.makeTempDir(label)
            canonical = try CanonicalHostKeyStore(
                fileURL: directory.appendingPathComponent("records.json")
            )
            store = PersistentHostKeyStore(canonical: canonical)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test("a native TOFU pin is visible to the canonical store")
    func nativeSaveIsCanonical() async throws {
        let fixture = try Fixture(label: "facade-save")
        defer { fixture.cleanUp() }
        let pin = SSHHostFingerprint(hash: "SHA256:" + String(repeating: "A", count: 43))

        try await fixture.store.saveFingerprint(
            pin, for: Self.host, port: Self.port
        )

        let canonicalPin = try fixture.canonical.lookup(host: Self.host, port: Self.port)
        guard case let .legacyFingerprintOnly(stored) = canonicalPin else {
            Issue.record("native TOFU did not write the canonical store")
            return
        }
        #expect(stored == pin)

        let entries = try fixture.canonical.allTrustedHosts()
        #expect(entries.count == 1)
        #expect(entries.first?.fingerprint == pin)
    }

    @Test("a canonical pin is visible to the native path")
    func canonicalPinIsNative() async throws {
        let fixture = try Fixture(label: "facade-read")
        defer { fixture.cleanUp() }
        let pin = SSHHostFingerprint(hash: "SHA256:" + String(repeating: "B", count: 43))
        try fixture.canonical.importLegacyFingerprints(["\(Self.host):\(Self.port)": pin])

        let seen = try await fixture.store.knownFingerprint(for: Self.host, port: Self.port)
        #expect(seen == pin)
    }

    @Test("a corrupt record is an error, not a first-contact pin")
    func corruptRecordFailsClosed() async throws {
        let fixture = try Fixture(label: "facade-corrupt")
        defer { fixture.cleanUp() }
        // A record whose own fields disagree with its key material.
        let bad = HostKeyRecord(
            fingerprint: SSHHostFingerprint(hash: "SHA256:" + String(repeating: "C", count: 43)),
            keyType: "ssh-ed25519",
            keyBlob: HostKeyFixtureSupport.syntheticEd25519Record().keyBlob,
            capability: .nativeAndOpenSSH
        )
        // Corrupt state has to be planted in the file: every public write API
        // refuses a record that disagrees with its own key material.
        let file = CanonicalHostKeyFile(
            records: ["\(Self.host):\(Self.port)": bad],
            legacyFingerprints: [:]
        )
        try JSONEncoder().encode(file).write(
            to: fixture.directory.appendingPathComponent("records.json")
        )

        do {
            _ = try await fixture.store.knownFingerprint(for: Self.host, port: Self.port)
            Issue.record("a corrupt record must not become a nil pin")
        } catch SSHHostKeyStoreError.corruptRecord {
            // expected
        }
    }

    @Test("forgetting a host removes both the record and the legacy pin")
    func forgetRemovesEverything() async throws {
        let fixture = try Fixture(label: "facade-forget")
        defer { fixture.cleanUp() }
        let pin = SSHHostFingerprint(hash: "SHA256:" + String(repeating: "D", count: 43))
        try fixture.canonical.importLegacyFingerprints(["\(Self.host):\(Self.port)": pin])
        #expect(try fixture.canonical.allTrustedHosts().count == 1)

        try fixture.canonical.forget(host: Self.host, port: Self.port)

        #expect(try fixture.canonical.allTrustedHosts().isEmpty)
        let seen = try await fixture.store.knownFingerprint(for: Self.host, port: Self.port)
        #expect(seen == nil)
    }
}
