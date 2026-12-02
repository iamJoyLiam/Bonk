//
//  NativeSSHSession.swift
//  Bonk
//
//  VNext — Native engine session (T2.1).
//  Wraps Citadel SSHClient; multiplexes PTY / Exec / SFTP on one connection.
//

#if os(macOS)
import Citadel
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOFoundationCompat
import NIOFoundationEssentialsCompat
import os

final class NativeSSHSession: SSHSession, @unchecked Sendable {
    let client: SSHClient
    private let _endpoint: SSHEndpoint
    private let stateBox = NIOLockedValueBox<SSHSessionState>(.connected)
    // /  N×TCP  HostKey， init
    private let pooledConfig: SSHConnectionConfig?
    private let pooledHostKeyStore: (any SSHHostKeyStore)?

    var endpoint: SSHEndpoint { _endpoint }
    var state: SSHSessionState { stateBox.withLockedValue { $0 } }

    init(client: SSHClient, endpoint: SSHEndpoint) {
        self.client = client
        self._endpoint = endpoint
        pooledConfig = nil
        pooledHostKeyStore = nil
    }

    init(client: SSHClient, endpoint: SSHEndpoint, config: SSHConnectionConfig, hostKeyStore: any SSHHostKeyStore) {
        self.client = client
        self._endpoint = endpoint
        pooledConfig = config
        pooledHostKeyStore = hostKeyStore
    }

    func openPTY(size: TerminalSize) async throws -> any SSHPTYChannel {
        let pty = PTYSession()
        pty.start(client: client, cols: size.cols, rows: size.rows, termType: "xterm-256color")
        // Adapter so PTYSession vends SSHPTYChannel — reuse existing PTYSession as channel
        return PTYSessionChannelAdapter(pty: pty)
    }

    func execute(_ command: String) async throws -> SSHCommandResult {
        try await execute(command, registerHandle: nil)
    }

    /// Executes a command and registers a live cancellation handle.
    ///
    /// Previously this overload was not implemented here, so it fell through to
    /// the protocol extension in `SSHSession.swift` — which discards the handle
    /// with `_ = registerHandle`. The consequence was not a missing
    /// optimisation: `AgentExecutionManager` had nothing to interrupt, so the
    /// Stop button was inert for every Secure Enclave host. `AgentRuntime.cancel`
    /// also cancels the Swift `Task`, but the Citadel await is an
    /// `EventLoopFuture` and is not cancellation-cooperative, so the loop stayed
    /// parked inside it.
    ///
    /// Two independent things have to be true for Stop to work, and they are
    /// tested separately because either can fail alone:
    ///
    /// 1. a handle is registered with the execution manager, and
    /// 2. cancelling that handle actually stops a running command.
    ///
    /// `NativeExecCancellationHandle` covers both, and documents the cost of
    /// what Citadel exposes.
    func execute(
        _ command: String,
        registerHandle: CommandHandleRegistration?
    ) async throws -> SSHCommandResult {
        let handle = NativeExecCancellationHandle(client: client)
        // Registered before the await, so a cancel racing startup is observed
        // rather than lost — the registration is the sync boundary.
        await registerHandle?(handle)
        let buffer = try await handle.run(command)
        return SSHCommandResult(output: String(buffer: buffer), exitCode: 0)
    }

    func openSFTP() async throws -> any SFTPChannel {
        let sftp = try await client.openSFTP()
        if let cfg = pooledConfig, let store = pooledHostKeyStore {
            return CitadelSFTPChannel(sftp: sftp, client: client, pooledConfig: cfg, hostKeyStore: store)
        }
        return CitadelSFTPChannel(sftp: sftp, client: client)
    }

    func close() async {
        stateBox.withLockedValue { $0 = .disconnected }
        try? await client.close()
    }
}

// MARK: - Deadline

/// How long one command may run before it is terminated for its own sake.
///
/// Three different things get confused when a timeout is added to a command
/// path, and they have different right answers:
///
/// - **Connection establishment** — already bounded, by the existing connect
///   timeout. Not this type's job.
/// - **User cancellation** — the Stop button. Already handled by
///   `NativeExecCancellationHandle`, and the user decides when.
/// - **A command that never finishes** — the case here. Nothing in the system
///   will ever notice; the loop is parked inside a non-cooperative future and the
///   run's own wall-clock budget cannot fire because it is only checked between
///   iterations.
///
/// The bound is derived rather than picked: `AgentBudgetController` allows a run
/// 10 minutes of wall clock, so a single command is capped at the same figure.
/// A command cannot therefore consume more than the run containing it, and this
/// bound can never fire before the budget would have halted the run anyway.
/// That is deliberately *not* the 30s the OpenSSH transport uses — 30s is a
/// reasonable figure for an interactive probe and far too short for
/// `npm install`, which the agent legitimately runs.
///
/// Note what is **not** enforced here: an idle or no-output timeout. Citadel's
/// `executeCommand` buffers until completion and exposes no progress signal, so
/// "no output yet" is indistinguishable from "no output ever". Inventing a
/// progress signal would mean pretending to observe something unobservable.
/// Silently-running commands are caught by the lifetime bound instead.
enum AgentCommandDeadline {
    /// Matches `AgentBudgetController`'s default wall-clock budget.
    static let maxLifetime = Duration.seconds(600)

    enum Outcome: Equatable {
        case withinBudget
        case exceeded
    }

    /// Pure, so the boundary is testable without waiting ten minutes.
    static func evaluate(elapsed: Duration, limit: Duration = maxLifetime) -> Outcome {
        elapsed >= limit ? .exceeded : .withinBudget
    }

    /// Build the error for a breach of `limit`.
    ///
    /// A function, not a stored constant: the error has to name the bound that
    /// was actually applied. A single pre-built value carrying the default would
    /// report "exceeded its 600 seconds" for a run bounded at 0.6s, which is
    /// worse than no detail — it is confidently wrong.
    static func exceededError(limit: Duration = maxLifetime) -> CommandDeadlineExceeded {
        CommandDeadlineExceeded(maxLifetime: limit)
    }
}

/// One-shot flag shared between a task group and its parent.
///
/// A class because `NIOLockedValueBox` is a struct: capturing one in a child
/// task captures a copy, and the parent's write never lands.
private final class DeadlineLatch: @unchecked Sendable {
    private let state = NIOLockedValueBox<Bool>(false)
    func fire() { state.withLockedValue { $0 = true } }
    var didFire: Bool { state.withLockedValue { $0 } }
}

struct CommandDeadlineExceeded: Error, LocalizedError {
    let maxLifetime: Duration

    var errorDescription: String? {
        "Command exceeded its \(maxLifetime) time limit and was terminated."
    }
}

// MARK: - Cancellation

/// Cancellation authority for a command running on a Citadel-backed session.
///
/// Citadel's `executeCommand` creates its exec channel internally and never
/// hands it back, so there is no channel to close. `SSHClient.close()` is the
/// only termination primitive it exposes, and it closes the whole connection —
/// which does stop the remote command, because closing the connection closes
/// every channel on it.
///
/// That makes this a blunt instrument, and it is worth being plain about the
/// trade-off rather than presenting it as equivalent to a per-command
/// interrupt: cancelling an agent command here also drops the multiplexed PTY
/// the user is typing in. The alternative — leaving the handle unimplemented —
/// is worse, because the user presses Stop, nothing happens, and a destructive
/// command runs to completion. Failing loudly and recoverably beats failing
/// silently, but this is a real limitation and the next thing to fix is a
/// Citadel API that returns the exec channel.
///
/// Escalation is intentionally all-or-nothing at the connection level: there is
/// no way to send SIGINT to one channel without the channel, so `interrupt` and
/// `terminate` are no-ops and only `close` acts. Repeating a close is harmless
/// and keeps the manager's escalation ladder working unchanged.
final class NativeExecCancellationHandle: CommandExecutionHandle, @unchecked Sendable {
    private let client: SSHClient
    /// Latch so a late escalation after a completed cancel does not re-close a
    /// connection the user may have reconnected in the meantime.
    private let cancelled = NIOLockedValueBox<Bool>(false)

    init(client: SSHClient) {
        self.client = client
    }

    /// Run the command, and stop waiting for it if cancellation arrives.
    ///
    /// The Citadel future is not cancellation-cooperative, so `Task.cancel()`
    /// alone leaves it running: the `withTaskCancellationHandler` closes the
    /// connection, which fails the underlying promise, which is what actually
    /// unblocks the await. Without that, cancelling the task would be cosmetic.
    func run(_ command: String, deadline: Duration = AgentCommandDeadline.maxLifetime) async throws -> ByteBuffer {
        // `SSHClient` is not `Sendable`, but this handle is `@unchecked
        // Sendable` and every use here is on the session that owns the client:
        // `run` from the caller's task, and `close` from the cancellation
        // handler. There is no concurrent mutation of the client's own state
        // here — `close` is idempotent and latched above. Marking the capture
        // non-Sendable would push the same unsafety somewhere less visible.
        nonisolated(unsafe) let client = client

        let started = ContinuousClock.now
        // Set by the watchdog the moment the deadline is judged breached. It has
        // to be read on the error path too: closing the connection makes
        // `executeCommand` throw, and that throw races the watchdog's own
        // completion. Without this flag the caller would see a transport error
        // and never learn the command was actually a timeout.
        //
        // Reference-typed on purpose. `NIOLockedValueBox` is a struct, so
        // capturing it in the watchdog task captures a copy and the write is
        // invisible to this function — the flag would silently always read
        // `false` and every timeout would be reported as a transport error.
        let deadlineFired = DeadlineLatch()

        return try await withThrowingTaskGroup(of: ByteBuffer?.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await client.executeCommand(command)
                } onCancel: {
                    Task { await self.close() }
                }
            }
            group.addTask { [self] in
                // Must NOT be `try?`. Leaving the group scope cancels this task,
                // and a swallowed CancellationError would fall through to the
                // body below — firing the deadline and closing the connection
                // after a command that had already succeeded. That is what made
                // fast commands fail while long ones passed.
                do {
                    try await Task.sleep(for: deadline)
                } catch {
                    return nil
                }
                // The command outlived its budget. Closing is what actually
                // stops it — the future above is not cancellation-cooperative,
                // so without this the timeout would only stop *waiting*, and the
                // remote command would keep running exactly as before.
                // Flag first: `close()` tears the connection down, which makes
                // the command task throw, and that throw can win the race against
                // this task's own completion. Firing after the close would let
                // the transport error surface first and every timeout would be
                // reported as a lost connection.
                deadlineFired.fire()
                await close()
                return nil
            }
            defer { group.cancelAll() }

            do {
                guard let result = try await group.next(), let buffer = result else {
                    throw CancellationError()
                }
                return buffer
            } catch {
                // The watchdog fired: report the timeout, not the transport error
                // it produced on the way down. Falling through to `error` would
                // tell the agent "connection lost" for a command that simply ran
                // too long.
                if deadlineFired.didFire,
                   AgentCommandDeadline.evaluate(
                       elapsed: ContinuousClock.now - started, limit: deadline
                   ) == .exceeded {
                    throw AgentCommandDeadline.exceededError(limit: deadline)
                }
                throw error
            }
        }
    }

    func interrupt() async throws {
        // No exec channel to signal. See the type comment.
    }

    func terminate() async throws {
        // No exec channel to signal. See the type comment.
    }

    func close() async {
        let alreadyCancelled = cancelled.withLockedValue { seen -> Bool in
            let first = !seen
            seen = true
            return first
        }
        guard alreadyCancelled else { return }
        try? await client.close()
    }

    /// Test seam: whether cancellation has been requested.
    var hasCancelled: Bool { cancelled.withLockedValue { $0 } }
}

// MARK: - Adapters

private final class PTYSessionChannelAdapter: SSHPTYChannel, @unchecked Sendable {
    private let pty: PTYSession
    init(pty: PTYSession) { self.pty = pty }

    var output: AsyncStream<String> { pty.makeRawOutputStream() }

    func write(_ data: Data) async throws {
        try await pty.sendInput(Array(data)[...])
    }

    func resize(cols: Int, rows: Int) async throws {
        try await pty.resize(cols: cols, rows: rows)
    }

    func close() async { pty.close() }
}

/// `SSHClient` is not `Sendable`; the channel needs to close it from a
/// `@Sendable` cancellation/timeout handler. Single owner, no concurrent mutation.
private final class SendableSSHClient: @unchecked Sendable {
    let client: SSHClient
    init(_ client: SSHClient) { self.client = client }
    func close() async throws { try await client.close() }
}

private final class CitadelSFTPChannel: SFTPChannel {
    private let sftp: SFTPClient
    private let client: SendableSSHClient
    private let pooledConfig: SSHConnectionConfig?
    private let pooledHostKeyStore: (any SSHHostKeyStore)?
    init(sftp: SFTPClient, client: SSHClient, pooledConfig: SSHConnectionConfig? = nil, hostKeyStore: (any SSHHostKeyStore)? = nil) {
        self.sftp = sftp
        self.client = SendableSSHClient(client)
        self.pooledConfig = pooledConfig
        self.pooledHostKeyStore = hostKeyStore
    }

    func realPath() async throws -> String {
        try await sftp.getRealPath(atPath: ".")
    }

    func listDirectory(at path: String) async throws -> [SFTPFileEntry] {
        let names = try await sftp.listDirectory(atPath: path)
        var result: [SFTPFileEntry] = []
        for name in names {
            for component in name.components {
                if component.filename == "." || component.filename == ".." { continue }
                let isDir = component.longname.hasPrefix("d")
                let fullPath = (path as NSString).appendingPathComponent(component.filename)
                result.append(SFTPFileEntry(
                    id: fullPath, name: component.filename, path: fullPath,
                    isDirectory: isDir, size: component.attributes.size ?? 0,
                    permissions: component.attributes.permissions ?? 0,
                    modifiedAt: component.attributes.accessModificationTime?.modificationTime,
                    longname: component.longname
                ))
            }
        }
        result.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return result
    }

    func createDirectory(at path: String) async throws {
        try await sftp.createDirectory(atPath: path)
    }

    func remove(at path: String, isDirectory: Bool) async throws {
        if isDirectory {
            try await sftp.rmdir(at: path)
        } else {
            try await sftp.remove(at: path)
        }
    }

    func upload(_ localURL: URL, to remotePath: String, operationID: UUID, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try await SFTPWatchdog.run(sftp: sftp, alsoClose: { [client] in try? await client.close() }) {
            try await self.uploadCore(localURL, to: remotePath, operationID: operationID, onProgress: onProgress)
        }
    }

    private func uploadCore(_ localURL: URL, to remotePath: String, operationID: UUID, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let total = (attrs[.size] as? UInt64) ?? 0
        // Atomic: upload to .bonk.part, verify, then rename
        let tempRemotePath = remotePath + ".bonk.part"
        try? await sftp.remove(at: tempRemotePath)
        var resumeOffset: UInt64 = 0
        do {
            // Parallel runs on its own TCP sessions. It does not write through
            // `sftp`, so a failure leaves the live channel for the single stream.
            // Route the VNext Citadel path through the same SFTPTransferPlanner
            // policy as legacy (size + RTT + operation), not a separate
            // SFTPParallelStrategy. Pipeline is set to 128 elsewhere.
            let decision = SFTPTransferPlanner.profile(sizeBytes: total, rttMs: nil, operation: .write)
            if let poolShards = decision.poolShards, total > 0,
               let cfg = pooledConfig, let store = pooledHostKeyStore {
                let shards = poolShards
                Log.sftp.info("[POOL] planner \(decision.rawValue) try N×TCP upload total=\(total) shards=\(shards)")
                do {
                    let pool = try await SFTPMultiTCPPool.makePool(config: cfg, hostKeyStore: store, count: shards)
                    do {
                        try await SFTPParallelTransferEngine.parallelUploadMultiTCP(
                            handles: pool,
                            remotePath: tempRemotePath,
                            localURL: localURL,
                            totalBytes: total,
                            isCancelled: { Task.isCancelled },
                            onProgress: onProgress
                        )
                        // Release every pooled session before rename. A file another
                        // session still has open is renamed as SSH_FX_FAILURE, and a
                        // deferred Task closes them only after that failure.
                        for handle in pool { await handle.close() }
                        try await verifyAndRenameRemote(tempPath: tempRemotePath, finalPath: remotePath, expectedBytes: total, sftp: sftp, localURL: localURL)
                    } catch {
                        for handle in pool { await handle.close() }
                        throw error
                    }
                    if total == 0 { onProgress(1.0) }
                    return
                } catch is CancellationError {
                    try? await sftp.remove(at: tempRemotePath)
                    throw SFTPServiceError.transferCancelled
                } catch let err as SFTPServiceError where err == .transferCancelled {
                    try? await sftp.remove(at: tempRemotePath)
                    throw err
                } catch {
                    Log.sftp.warning("[POOL] N×TCP upload failed, fallback to single stream: \(String(describing: error))")
                    // Pooled shards write out of order, so a partial .part can
                    // contain holes yet have the right size. Size-only resume
                    // could upload a hole-punched file; restart from 0 cleanly.
                    try? await sftp.remove(at: tempRemotePath)
                    resumeOffset = 0
                }
            }
            //  
            let flags: SFTPOpenFileFlags = resumeOffset > 0
                ? [.write, .create]
                : [.write, .create, .truncate]
            let file = try await sftp.openFile(filePath: tempRemotePath, flags: flags)
            let remoteFile = SendableSFTPFile(file)
            do {
                if resumeOffset > 0 {
                    try await resumeSingleStreamUpload(
                        localURL: localURL, total: total, resumeOffset: resumeOffset,
                        remoteFile: remoteFile, onProgress: onProgress
                    )
                } else {
                    try await singleStreamUpload(localURL: localURL, total: total, remoteFile: remoteFile, onProgress: onProgress)
                }
                if total == 0 { onProgress(1.0) }
                try? await file.close()
                try await verifyAndRenameRemote(tempPath: tempRemotePath, finalPath: remotePath, expectedBytes: total, sftp: sftp, localURL: localURL)
            } catch {
                try? await file.close()
                try? await sftp.remove(at: tempRemotePath)
                throw error
            }
        } catch {
            try? await sftp.remove(at: tempRemotePath)
            throw error
        }
    }

    /// Verify `.part` bytes `0..length` match the local source `0..length`.
    ///
    /// Size equality is not proof: a pooled transfer can leave holes. Reading
    /// back and comparing makes a contiguous-prefix check before any trust in
    /// the partial file (and before any future resume).
    private func contiguousPrefixMatches(
        tempPath: String, localURL: URL, length: UInt64, sftp: SFTPClient
    ) async -> Bool {
        guard length > 0 else { return true }
        let cap = min(length, UInt64(UInt32.max))
        // Local bytes.
        let localData: Data
        do {
            let localReader = try SFTPTransferActor(url: localURL)
            localData = try await localReader.readChunk(offset: 0, length: Int(cap))
            await localReader.close()
        } catch {
            return false
        }
        // Remote bytes.
        let remoteData: Data
        do {
            let remoteFile = try await sftp.openFile(filePath: tempPath, flags: [.read])
            let buf = try await remoteFile.read(from: 0, length: UInt32(cap))
            remoteData = Data(buffer: buf)
            try? await remoteFile.close()
        } catch {
            return false
        }
        return localData.count == remoteData.count && localData == remoteData
    }

    private func remotePartSize(_ path: String, sftp: SFTPClient) async -> UInt64? {
        let attributes = try? await sftp.getAttributes(at: path)
        return attributes?.size
    }

    private func verifyAndRenameRemote(tempPath: String, finalPath: String, expectedBytes: UInt64, sftp: SFTPClient, localURL: URL? = nil) async throws {
        if expectedBytes > 0 {
            let attrs = try await sftp.getAttributes(at: tempPath)
            guard let size = attrs.size, size == expectedBytes else {
                let got = attrs.size ?? 0
                try? await sftp.remove(at: tempPath)
                throw SFTPServiceError.operationFailed("Upload incomplete: expected \(expectedBytes) got \(got)")
            }
        }
        // Content verify: size equality is not proof of no holes.
        if let localURL, expectedBytes > 0 {
            let ok = await contiguousPrefixMatches(tempPath: tempPath, localURL: localURL, length: expectedBytes, sftp: sftp)
            guard ok else {
                try? await sftp.remove(at: tempPath)
                throw SFTPServiceError.operationFailed("Upload integrity check failed: partial content does not match source")
            }
        }
        // v3 rename does not replace an existing file; it returns
        // SSH_FX_FAILURE. The old ordering `remove(final); rename` destroyed
        // the original before proving the rename would succeed. Back it up,
        // then restore on failure, and keep `tempPath` intact if anything
        // fails. Citadel has no `posix-rename@openssh.com`, so this is the
        // best-effort atomic form on v3.
        let backupPath = finalPath + ".bonk.bak"
        try? await sftp.remove(at: backupPath)
        let hadFinal = (try? await sftp.getAttributes(at: finalPath)) != nil
        if hadFinal {
            try? await sftp.rename(at: finalPath, to: backupPath, flags: 0)
        }
        do {
            try await sftp.rename(at: tempPath, to: finalPath, flags: 0)
            if hadFinal { try? await sftp.remove(at: backupPath) }
        } catch {
            // Roll back: put the original back, leave the verified .part.
            if hadFinal { try? await sftp.rename(at: backupPath, to: finalPath, flags: 0) }
            throw error
        }
    }

    private func singleStreamUpload(localURL: URL, total: UInt64, remoteFile: SendableSFTPFile, onProgress: @Sendable @escaping (Double) -> Void) async throws {
        let reader = try SFTPTransferActor(url: localURL)
        defer { await reader.close() }
        let chunkSize = SFTPParallelStrategy.chunkSize(for: total)
        let pipelineDepth: Int = SFTPParallelStrategy.pipelinePerShard(shards: 1, totalBytes: total)
        var offset: UInt64 = 0
        var completedBytes: UInt64 = 0
        var pending = 0
        var lastProgress: Double = -1
        var lastEmit = Date.distantPast
        let throttle: TimeInterval = 0.0 // 1:1
        try await withThrowingTaskGroup(of: Int.self) { group in
            while true {
                while pending < pipelineDepth {
                    let chunkData = try await reader.readChunk(offset: offset, length: chunkSize)
                    guard !chunkData.isEmpty else { break }
                    let chunkOffset = offset
                    offset += UInt64(chunkData.count)
                    pending += 1
                    group.addTask {
                        try await SFTPTransferEngine.writeChunk(remoteFile, data: chunkData, at: chunkOffset)
                    }
                }
                if pending == 0 { break }
                guard let written = try await group.next() else { break }
                pending -= 1
                completedBytes += UInt64(written)
                let progress = total > 0 ? Double(completedBytes) / Double(total) : 1.0
                let now = Date()
                if progress >= 1.0 || now.timeIntervalSince(lastEmit) >= throttle {
                    lastProgress = progress; lastEmit = now
                    onProgress(min(progress, 1.0))
                }
            }
            try await group.waitForAll()
        }
    }

    func download(_ remotePath: String, to localURL: URL, operationID: UUID, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let attrs = try? await sftp.getAttributes(at: remotePath)
        let total = attrs?.size ?? 0
        let tempURL = URL(fileURLWithPath: localURL.path + ".bonk.part")
        try? FileManager.default.removeItem(at: tempURL)
        do {
            if total > 0, SFTPParallelStrategy.shouldUseParallel(totalBytes: total),
               let cfg = pooledConfig, let store = pooledHostKeyStore {
                let shards = SFTPParallelStrategy.shardCount(for: total)
                Log.sftp.info("[POOL] try N×TCP download total=\(total) shards=\(shards)")
                do {
                    let pool = try await SFTPMultiTCPPool.makePool(config: cfg, hostKeyStore: store, count: shards)
                    do {
                        try await SFTPParallelTransferEngine.parallelDownloadMultiTCP(
                            handles: pool,
                            remotePath: remotePath,
                            localURL: tempURL,
                            totalBytes: total,
                            isCancelled: { Task.isCancelled },
                            onProgress: onProgress
                        )
                        for handle in pool { await handle.close() }
                    } catch {
                        for handle in pool { await handle.close() }
                        throw error
                    }
                    try await verifyAndMove(tempURL: tempURL, finalURL: localURL, expectedBytes: total)
                    if total == 0 { onProgress(1.0) }
                    return
                } catch is CancellationError {
                    try? FileManager.default.removeItem(at: tempURL)
                    throw SFTPServiceError.transferCancelled
                } catch let err as SFTPServiceError where err == .transferCancelled {
                    try? FileManager.default.removeItem(at: tempURL)
                    throw err
                } catch {
                    Log.sftp.warning("[POOL] N×TCP download failed, fallback to single stream: \(String(describing: error))")
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
            // -> temp
            let file = try await sftp.openFile(filePath: remotePath, flags: [.read])
            let remoteFile = SendableSFTPFile(file)
            do {
                try await singleStreamDownload(total: total, remoteFile: remoteFile, localURL: tempURL, onProgress: onProgress)
                try? await file.close()
                try await verifyAndMove(tempURL: tempURL, finalURL: localURL, expectedBytes: total)
            } catch {
                try? await file.close()
                try? FileManager.default.removeItem(at: tempURL)
                throw error
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    private func verifyAndMove(tempURL: URL, finalURL: URL, expectedBytes: UInt64) async throws {
        if expectedBytes > 0 {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: tempURL.path),
                  let size = attrs[.size] as? UInt64, size == expectedBytes else {
                let got = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? UInt64) ?? 0
                throw SFTPServiceError.operationFailed("Download incomplete: expected \(expectedBytes) got \(got)")
            }
            if let fhValue = FileHandle(forReadingAtPath: tempURL.path) { try? fhValue.synchronizeFile(); fhValue.closeFile() }
            let fdValue = Darwin.open(tempURL.path, O_RDONLY)
            if fdValue >= 0 { _ = Darwin.fsync(fdValue); Darwin.close(fdValue) }
        } else {
            if let fhValue = FileHandle(forReadingAtPath: tempURL.path) { try? fhValue.synchronizeFile(); fhValue.closeFile() }
        }
        if FileManager.default.fileExists(atPath: finalURL.path) { try? FileManager.default.removeItem(at: finalURL) }
        try FileManager.default.moveItem(at: tempURL, to: finalURL)
    }

    private func singleStreamDownload(total: UInt64, remoteFile: SendableSFTPFile, localURL: URL, onProgress: @Sendable @escaping (Double) -> Void) async throws {
        FileManager.default.createFile(atPath: localURL.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: localURL.path) else {
            throw SFTPServiceError.operationFailed("Cannot open local file for writing: \(localURL.path)")
        }
        defer { handle.closeFile() }
        let chunkSize: UInt32 = UInt32(SFTPParallelStrategy.chunkSize(for: total))
        let pipelineDepth: Int = SFTPParallelStrategy.pipelinePerShard(shards: 1, totalBytes: total)
        var nextReadOffset: UInt64 = 0
        var nextWriteOffset: UInt64 = 0
        var pending: [UInt64: Data] = [:]
        var readDone = false
        var inFlight = 0
        var lastProgress: Double = -1
        var lastEmit = Date.distantPast
        let throttle: TimeInterval = 0.0 // 1:1
        try await withThrowingTaskGroup(of: (UInt64, Data).self) { group in
            while !readDone || inFlight > 0 {
                while !readDone && inFlight < pipelineDepth {
                    let readOffset = nextReadOffset
                    nextReadOffset += UInt64(chunkSize)
                    inFlight += 1
                    group.addTask {
                        try await SFTPTransferEngine.readChunk(remoteFile, offset: readOffset, length: chunkSize)
                    }
                }
                guard let (readOffset, data) = try await group.next() else { break }
                inFlight -= 1
                if data.isEmpty {
                    // EOF (not short read). Guard the subtraction against small totals.
                    if readOffset >= total
                        || (total >= UInt64(chunkSize) && readOffset >= total - UInt64(chunkSize)) { readDone = true }
                    continue
                }
                if data.count < Int(chunkSize), readOffset + UInt64(data.count) < total {
                    // Short read, not EOF: re-queue the gap so in-order write
                    // does not stall / truncate on servers that short-read.
                    let gapStart = readOffset + UInt64(data.count)
                    let gapLen = UInt32(min(UInt64(chunkSize) - UInt64(data.count), total - gapStart))
                    let gapOff = gapStart
                    inFlight += 1
                    group.addTask {
                        try await SFTPTransferEngine.readChunk(remoteFile, offset: gapOff, length: gapLen)
                    }
                }
                pending[readOffset] = data
                if readOffset + UInt64(data.count) >= total { readDone = true }
                while let bytes = pending.removeValue(forKey: nextWriteOffset) {
                    let bookmark = bytes
                    try handle.write(contentsOf: bookmark)
                    nextWriteOffset += UInt64(bookmark.count)
                    // Unknown size: indeterminate ProgressView (total==0) — don't fake real %.
                    let progress: Double = total > 0 ? Double(nextWriteOffset) / Double(total) : (readDone ? 1.0 : Double(nextWriteOffset) / Double(nextWriteOffset + UInt64(chunkSize)))
                    let now2 = Date()
                    if progress >= 1.0 || now2.timeIntervalSince(lastEmit) >= throttle {
                        lastProgress = progress; lastEmit = now2
                        onProgress(min(progress, 1.0))
                    }
                }
            }
            try await group.waitForAll()
        }
        if total == 0 { onProgress(1.0) } else if lastProgress < 1.0, nextWriteOffset == total { onProgress(1.0) }
        if total > 0, nextWriteOffset != total {
            throw SFTPServiceError.operationFailed("Download incomplete singleStream: expected \(total) got \(nextWriteOffset)")
        }
    }

    // MARK: - Resume helpers
    private func resumeSingleStreamUpload(localURL: URL, total: UInt64, resumeOffset: UInt64, remoteFile: SendableSFTPFile, onProgress: @Sendable @escaping (Double) -> Void) async throws {
        let reader = try SFTPTransferActor(url: localURL)
        defer { await reader.close() }
        let chunkSize = SFTPParallelStrategy.chunkSize(for: total - resumeOffset)
        let pipelineDepth = SFTPParallelStrategy.pipelinePerShard(shards: 1, totalBytes: total - resumeOffset)
        var offset = resumeOffset
        var completed = resumeOffset
        onProgress(Double(resumeOffset)/Double(total))
        try await withThrowingTaskGroup(of: Int.self) { group in
            var pending = 0
            while offset < total {
                while pending < pipelineDepth && offset < total {
                    let remaining = total - offset
                    let len = Int(min(UInt64(chunkSize), remaining))
                    let data = try await reader.readChunk(offset: offset, length: len)
                    guard !data.isEmpty else { break }
                    let off = offset
                    offset += UInt64(data.count)
                    pending += 1
                    group.addTask { try await SFTPTransferEngine.writeChunk(remoteFile, data: data, at: off) }
                }
                if pending == 0 { break }
                guard let written = try await group.next() else { break }
                pending -= 1
                completed += UInt64(written)
                onProgress(min(Double(completed)/Double(total), 1.0))
            }
            try await group.waitForAll()
        }
    }

    private func resumeSingleStreamDownload(total: UInt64, resumeOffset: UInt64, remoteFile: SendableSFTPFile, localURL: URL, onProgress: @Sendable @escaping (Double) -> Void) async throws {
        guard let handle = FileHandle(forWritingAtPath: localURL.path) else { return }
        defer { handle.closeFile() }
        try handle.seekToEnd()
        let chunkSize: UInt32 = UInt32(SFTPParallelStrategy.chunkSize(for: total - resumeOffset))
        let depth = SFTPParallelStrategy.pipelinePerShard(shards: 1, totalBytes: total - resumeOffset)
        var nextRead = resumeOffset
        var nextWrite = resumeOffset
        var pending: [UInt64: Data] = [:]
        var readDone = false
        var inFlight = 0
        onProgress(Double(resumeOffset)/Double(total))
        try await withThrowingTaskGroup(of: (UInt64, Data).self) { group in
            while !readDone || inFlight > 0 {
                while !readDone && inFlight < depth {
                    if nextRead >= total { readDone = true; break }
                    let len = UInt32(min(UInt64(chunkSize), total - nextRead))
                    let off = nextRead
                    nextRead += UInt64(len)
                    inFlight += 1
                    group.addTask { try await SFTPTransferEngine.readChunk(remoteFile, offset: off, length: len) }
                }
                guard let (off, data) = try await group.next() else { break }
                inFlight -= 1
                if data.isEmpty || data.count < Int(chunkSize) { readDone = true }
                if !data.isEmpty { pending[off] = data }
                while let bytes = pending.removeValue(forKey: nextWrite) {
                    try handle.seek(toOffset: nextWrite)
                    try handle.write(contentsOf: bytes)
                    nextWrite += UInt64(bytes.count)
                    onProgress(min(Double(nextWrite)/Double(total), 1.0))
                    if nextWrite >= total { readDone = true }
                }
            }
            try await group.waitForAll()
        }
        onProgress(1.0)
    }

    func fileExists(at path: String) async -> Bool {
        do { _ = try await sftp.getAttributes(at: path); return true } catch { return false }
    }

    func close() async { try? await sftp.close() }
}
#endif
