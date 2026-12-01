//
//  SFTPMultiTCPPool.swift
// Bonk — N×TCP
//
//  N×TCP for large files to bypass congestion
//  Reuse auth and hostkey logic

#if os(macOS)
import Citadel
import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOSSH
import os.log

// MARK: - Pooled SFTP Handle

/// Holds client + SFTP. Carries pool identity for lifecycle tracing
/// (poolID shared per pool, index per handle). See P1 exit criteria.
final class PooledSFTPHandle: @unchecked Sendable {
    let sshClient: SSHClient
    let sftpClient: SFTPClient
    let poolID: UUID
    let index: Int
    init(sshClient: SSHClient, sftpClient: SFTPClient, poolID: UUID = UUID(), index: Int = 0) {
        self.sshClient = sshClient
        self.sftpClient = sftpClient
        self.poolID = poolID
        self.index = index
    }
    func close() async {
        Log.sftp.debug("[POOL] close pool=\(self.poolID.uuidString.prefix(8)) idx=\(self.index)")
        try? await sftpClient.close()
        try? await sshClient.close()
    }
}

// MARK: - Factory

enum SFTPMultiTCPPool {
    /// Create N SFTP channels
    /// With rate limiting and MaxSessions adaptation: concurrency ≤2, 100ms per batch; auto half-retry on MaxSessions
    static func makePool(
        config: SSHConnectionConfig,
        hostKeyStore: any SSHHostKeyStore,
        count: Int
    ) async throws -> [PooledSFTPHandle] {
        let poolID = UUID()
        Log.sftp.info("[POOL] build start pool=\(poolID.uuidString.prefix(8)) count=\(count) host=\(config.host)")
        // Adaptive: if request 8 but server MaxSessions=6, halve to 2
        var attemptCount = max(1, count)
        var lastError: Error?
        while attemptCount >= 1 {
            do {
                let pool = try await makePoolInternal(config: config, hostKeyStore: hostKeyStore, count: attemptCount, poolID: poolID)
                if attemptCount < count {
                    Log.sftp.warning("[POOL] MaxSessions probe: requested \(count) failed, succeeded with \(attemptCount) host=\(config.host)")
                }
                Log.sftp.info("[POOL] N×TCP pool created count=\(pool.count) host=\(config.host)")
                return pool
            } catch {
                lastError = error
                // Check MaxSessions/concurrency limit error
                if attemptCount > 2, isMaxSessionsError(error) {
                    let retry = max(2, attemptCount / 2)
                    Log.sftp.warning("[POOL] MaxSessions limit hit at \(attemptCount), retry \(retry) — \(String(describing: error))")
                    attemptCount = retry
                    // Backoff 300ms and retry to avoid immediate burst
                    try? await Task.sleep(for: .milliseconds(300))
                    continue
                }
                throw error
            }
        }
        throw lastError ?? SFTPServiceError.operationFailed("pool creation failed")
    }

    /// Internal creation — rate-limited concurrency 2, 100ms between batches
    private static func makePoolInternal(
        config: SSHConnectionConfig,
        hostKeyStore: any SSHHostKeyStore,
        count: Int,
        poolID: UUID
    ) async throws -> [PooledSFTPHandle] {
        var handles: [PooledSFTPHandle] = []
        handles.reserveCapacity(count)
        // Rate limit: concurrency 2, avoid burst hitting MaxStartups
        let maxConcurrent = 2
        var index = 0
        while index < count {
            let batchEnd = min(index + maxConcurrent, count)
            let batchCount = batchEnd - index
            do {
                let baseIndex = index
                try await withThrowingTaskGroup(of: PooledSFTPHandle.self) { group in
                    for offset in 0..<batchCount {
                        group.addTask {
                            let pair = try await makeOne(config: config, hostKeyStore: hostKeyStore, poolID: poolID, index: baseIndex + offset)
                            return pair
                        }
                    }
                    for try await handle in group {
                        handles.append(handle)
                    }
                }
            } catch {
                for handle in handles { await handle.close() }
                throw error
            }
            index = batchEnd
            if index < count {
                try? await Task.sleep(for: .milliseconds(100))
            }
            // Check cancellation between batches
            if Task.isCancelled { throw CancellationError() }
        }
        return handles
    }

    /// Check if error is MaxSessions/channel limit
    private static func isMaxSessionsError(_ error: Error) -> Bool {
        let msg = String(describing: error).lowercased()
        let keywords = ["too many", "maxsessions", "administratively prohibited", "channel open failed", "too many sessions", "open failed", "session open error", "unable to open channel", "resource shortage"]
        return keywords.contains { msg.contains($0) }
    }

    private static func makeOne(
        config: SSHConnectionConfig,
        hostKeyStore: any SSHHostKeyStore,
        poolID: UUID,
        index: Int
    ) async throws -> PooledSFTPHandle {
        let tag = "\(poolID.uuidString.prefix(8)):\(index)"
        Log.sftp.debug("[POOL] handle connect start \(tag)")
        do {
            return try await openHandle(
                config: config, hostKeyStore: hostKeyStore,
                poolID: poolID, index: index, wideWindow: true
            )
        } catch {
            // 8MB window is also the advertised max packet. Some servers answer
            // that channel with SFTPError.unsupportedVersion (NSError code 8)
            // and the parallel upload dies before a byte moves. The primary
            // session, which uses the default window, already spoke SFTP v3,
            // so the same host on the default window is the parallel retry.
            guard isCitadelSFTPRejection(error) else { throw error }
            Log.sftp.warning("[POOL] wide window rejected, retrying default window idx=\(index)")
            return try await openHandle(
                config: config, hostKeyStore: hostKeyStore,
                poolID: poolID, index: index, wideWindow: false
            )
        }
    }

    private static func isCitadelSFTPRejection(_ error: Error) -> Bool {
        (error as NSError).domain == "Citadel.SFTPError"
    }

    private static func openHandle(
        config: SSHConnectionConfig,
        hostKeyStore: any SSHHostKeyStore,
        poolID: UUID,
        index: Int,
        wideWindow: Bool
    ) async throws -> PooledSFTPHandle {
        let options: Set<SSHProtocolOption> = wideWindow
            ? [.maximumPacketSize(SFTPChannelTuning.windowBytes)]
            : []
        let sshClient = try await makeNativeClient(
            config: config, hostKeyStore: hostKeyStore, protocolOptions: options
        )
        do {
            let sftpClient = try await sshClient.openSFTP()
            return PooledSFTPHandle(sshClient: sshClient, sftpClient: sftpClient, poolID: poolID, index: index)
        } catch {
            try? await sshClient.close()
            throw error
        }
    }

    // Replicate TOFU — trust decision happens inside the handshake
    // callback (pre-auth); post-connect block below only persists
    // first-seen fingerprints and re-verifies as defense in depth.
    private static func makeNativeClient(
        config: SSHConnectionConfig,
        hostKeyStore: any SSHHostKeyStore,
        protocolOptions: Set<SSHProtocolOption>
    ) async throws -> SSHClient {
        let citadelAuth = try mapAuthMethod(config.authMethod, username: config.username)
        let fingerprintBox = NIOLockedValueBox<SSHHostFingerprint?>(nil)
        let expected = try await hostKeyStore.knownFingerprint(for: config.host, port: config.port)
        let validator = HostKeyValidator(expected: expected) { fingerprint in
            fingerprintBox.withLockedValue { $0 = fingerprint }
        }
        let sshClient = try await SSHClient.connect(
            host: config.host,
            port: Int(config.port),
            authenticationMethod: citadelAuth,
            hostKeyValidator: .custom(validator),
            reconnect: .never,
            algorithms: .all,
            protocolOptions: protocolOptions
        )
        // HostKey TOFU
        if let fingerprint = fingerprintBox.withLockedValue({ $0 }) {
            if let known = try await hostKeyStore.knownFingerprint(for: config.host, port: config.port) {
                guard known.hash == fingerprint.hash else {
                    try? await sshClient.close()
                    throw SSHServiceError.hostKeyMismatch(expected: known.hash, received: fingerprint.hash)
                }
            } else {
                try await hostKeyStore.saveFingerprint(fingerprint, for: config.host, port: config.port)
            }
        }
        return sshClient
    }

    private static func mapAuthMethod(_ method: SSHAuthMethod, username: String) throws -> SSHAuthenticationMethod {
        switch method {
        case let .password(password):
            return .passwordBased(username: username, password: password)
        case let .privateKey(pem):
            let raw = try decodePEM(pem)
            if let edKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
                return .ed25519(username: username, privateKey: edKey)
            }
            throw SSHServiceError.connectionFailed("Unsupported key type. Only Ed25519 supported.")
        case let .certificate(privateKeyPEM, _):
            let raw = try decodePEM(privateKeyPEM)
            if let edKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
                return .ed25519(username: username, privateKey: edKey)
            }
            throw SSHServiceError.connectionFailed("Certificate requires Ed25519.")
        case let .secureEnclaveKey(keyTag):
            let secureEnclaveKey = try SecureEnclaveKeyManager.getPrivateKey(tag: keyTag)
            return .custom(SecureEnclaveAuthDelegate(username: username, privateKey: secureEnclaveKey))
        }
    }

    private static func decodePEM(_ pem: String) throws -> Data {
        let base64 = pem.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("-----") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined()
        guard let data = Data(base64Encoded: base64) else {
            throw SSHServiceError.connectionFailed("Invalid base64 in PEM")
        }
        return data
    }
}
#endif
