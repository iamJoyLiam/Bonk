import Foundation
import Testing
@testable import Bonk

/// The resolver must not turn a raw `ssh-keyscan` result into trust.
///
/// `ssh-keyscan` is unauthenticated, so an active attacker controls what it
/// returns. The only evidence a first contact (or a legacy-pin migration) may
/// act on is the credential-free probe confirming that key in a real handshake.
/// These tests drive the production resolver with an injected candidate and
/// probe, so bypassing either one is an observable failure rather than a green
/// suite standing over dead code.
@Suite("A host key is trusted only after the credential-free probe accepts it")
struct ResolverProbeWiringTests {
    private static let host = "probe-wiring.test"

    /// Records the candidate it was asked to verify. A bypass of the production
    /// probe leaves `calls` empty, which is what makes these tests a wiring gate
    /// rather than a classifier unit test.
    private actor StubProbe: HostKeyProbing {
        let outcome: ProbeOutcome
        private var calls: [HostKeyRecord] = []

        init(outcome: ProbeOutcome) { self.outcome = outcome }

        func probe(
            host: String,
            port: UInt16,
            candidate: HostKeyRecord,
            timeout: Duration
        ) async -> ProbeOutcome {
            calls.append(candidate)
            return outcome
        }

        func observed() -> [HostKeyRecord] { calls }
    }

    private struct StubCandidateSource: HostKeyCandidateSource {
        let blob: Data?
        func candidateKey(host: String, port: UInt16) async -> Data? { blob }
    }

    private struct Fixture {
        let store: CanonicalHostKeyStore
        let directory: URL
        let record: HostKeyRecord

        init(label: String) throws {
            directory = try HostKeyFixtureSupport.makeTempDir(label)
            store = try CanonicalHostKeyStore(
                fileURL: directory.appendingPathComponent("records.json")
            )
            record = HostKeyFixtureSupport.syntheticEd25519Record()
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }

        func resolver(probe: any HostKeyProbing) -> OpenSSHKnownHostsResolver {
            OpenSSHKnownHostsResolver(
                store: store,
                probe: probe,
                candidateSource: StubCandidateSource(blob: record.keyBlob)
            )
        }
    }

    @Test("an inconclusive probe stores nothing and refuses the connection")
    func inconclusiveProbeWritesNoTrust() async throws {
        let fixture = try Fixture(label: "probe-inconclusive")
        defer { fixture.cleanUp() }
        let probe = StubProbe(outcome: .inconclusive)
        let resolver = fixture.resolver(probe: probe)

        do {
            _ = try await resolver.resolveKnownHostsFile(for: Self.host, port: 22)
            Issue.record("an inconclusive probe must not establish trust")
        } catch let error as ResolverError {
            #expect(error == .probeInconclusive)
        }

        let lookup = try fixture.store.lookup(host: Self.host, port: 22)
        #expect(lookup.record == nil, "no key material may be written on an inconclusive probe")
        let calls = await probe.observed()
        #expect(calls.count == 1, "the production probe must actually be called")
        #expect(calls.first?.fingerprint == fixture.record.fingerprint,
                "the probe must verify the exact key ssh-keyscan returned")
    }

    @Test("a rejected key stores nothing and names the presented key")
    func rejectedProbeWritesNoTrust() async throws {
        let fixture = try Fixture(label: "probe-rejected")
        defer { fixture.cleanUp() }
        let probe = StubProbe(outcome: .keyRejected)
        let resolver = fixture.resolver(probe: probe)

        do {
            _ = try await resolver.resolveKnownHostsFile(for: Self.host, port: 22)
            Issue.record("a rejected key must not establish trust")
        } catch let error as ResolverError {
            #expect(error == .probeRejected(presented: fixture.record.fingerprint))
        }

        let lookup = try fixture.store.lookup(host: Self.host, port: 22)
        #expect(lookup.record == nil)
        let calls = await probe.observed()
        #expect(calls.count == 1)
    }

    @Test("only an accepted probe writes the record")
    func acceptedProbeWritesTheVerifiedRecord() async throws {
        let fixture = try Fixture(label: "probe-accepted")
        defer { fixture.cleanUp() }
        let probe = StubProbe(outcome: .keyAcceptedAuthenticationRefused)
        let resolver = fixture.resolver(probe: probe)

        let file = try await resolver.resolveKnownHostsFile(for: Self.host, port: 22)
        defer { file.cleanUp() }

        let lookup = try fixture.store.lookup(host: Self.host, port: 22)
        let stored = try #require(lookup.record)
        #expect(stored.fingerprint == fixture.record.fingerprint)
        #expect(stored.keyBlob == fixture.record.keyBlob)
        let calls = await probe.observed()
        #expect(calls.count == 1)
    }

    @Test("a legacy pin is not completed unless the probe accepts the scanned key")
    func legacyPinStaysBareOnFailedProbe() async throws {
        let fixture = try Fixture(label: "probe-legacy")
        defer { fixture.cleanUp() }
        // A bare pin, not a complete record: the migration path is the one that
        // used to trust ssh-keyscan outright.
        try fixture.store.importLegacyFingerprints([
            "\(Self.host):22": fixture.record.fingerprint
        ])
        let probe = StubProbe(outcome: .inconclusive)
        let resolver = fixture.resolver(probe: probe)

        do {
            _ = try await resolver.resolveKnownHostsFile(for: Self.host, port: 22)
            Issue.record("a failed probe must not complete a legacy pin")
        } catch let error as ResolverError {
            #expect(error == .probeInconclusive)
        }

        let lookup = try fixture.store.lookup(host: Self.host, port: 22)
        #expect(lookup.record == nil, "the legacy pin must stay bare, not be backfilled")
        let calls = await probe.observed()
        #expect(calls.count == 1)
    }
}
