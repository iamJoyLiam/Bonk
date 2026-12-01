//
//  PersistentHostKeyStore.swift
//  Bonk
//
//  The native/SFTP view of the one canonical trust store.
//
//  This used to be an independent `UserDefaults` map (`com.bonk.hostKeys`).
//  Having two live authorities meant a pin changed in one place stayed stale in
//  the other — the exact shape of the host-key mismatch that prompted this
//  change. It is now a facade: every transport reads and writes the same
//  `CanonicalHostKeyStore` the OpenSSH resolver uses.
//
//  The legacy `UserDefaults` map is still read at launch by
//  `HostKeyTrustMigration` and imported into the canonical store. The only
//  remaining write to it is an explicit user "forget", so migration cannot
//  resurrect a pin the user deliberately removed.
//

import Foundation

struct PersistentHostKeyStore: SSHHostKeyStore {
    /// `nil` only when the canonical store could not be opened at all. A store
    /// that cannot be opened is not an empty store, so it never becomes a
    /// first-contact TOFU — it refuses the connection instead.
    private let canonical: CanonicalHostKeyStore?

    init() {
        canonical = try? CanonicalHostKeyStore(
            fileURL: CanonicalHostKeyStore.defaultFileURL()
        )
    }

    /// An injectable initializer for tests that must never reach the user's
    /// production trust store.
    init(canonical: CanonicalHostKeyStore) {
        self.canonical = canonical
    }

    func knownFingerprint(for host: String, port: UInt16) async throws -> SSHHostFingerprint? {
        guard let canonical else { throw SSHHostKeyStoreError.unavailable }
        switch try canonical.lookup(host: host, port: port) {
        case .absent:
            return nil
        case let .legacyFingerprintOnly(fingerprint):
            return fingerprint
        case let .complete(record):
            return record.fingerprint
        case let .invalidOrCorrupt(reason):
            throw SSHHostKeyStoreError.corruptRecord(reason: reason)
        }
    }

    func saveFingerprint(
        _ fingerprint: SSHHostFingerprint,
        for host: String,
        port: UInt16
    ) async throws {
        guard let canonical else { throw SSHHostKeyStoreError.unavailable }
        // A native first contact learns only a digest; the OpenSSH resolver
        // upgrades it to a full record with the real key material on first use,
        // and refuses to do so if the key no longer matches this pin.
        try canonical.importLegacyFingerprints([key(host, port): fingerprint])
    }

    private func key(_ host: String, _ port: UInt16) -> String {
        "\(host.lowercased()):\(port)"
    }
}
