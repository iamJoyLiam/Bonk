//
//  SFTPWatchdog.swift
//  Bonk
//
//  Citadel SFTP has no per-operation timeout and its EventLoopFutures are not
//  cancellation-cooperative; only closing the channel releases a pending
//  request. Bound a whole transfer and close on timeout or cancellation.
//

import Citadel
import Foundation

enum SFTPWatchdog {
    /// Whole-transfer bound on a Citadel SFTP operation.
    ///
    /// On timeout, or on cancellation, `sftp.close()` is called to release any
    /// in-flight `SFTPFile.read/write`. `SFTPTransferEngine` already bounds
    /// each individual read/write; this bounds the whole transfer.
    nonisolated static func run<T: Sendable>(
        sftp: SFTPClient,
        alsoClose: (@Sendable () async -> Void)? = nil,
        timeout: Duration = .seconds(600),
        operation: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        let closeAll: @Sendable () async -> Void = {
            try? await sftp.close()
            await alsoClose?()
        }
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await operation()
                } onCancel: {
                    Task { await closeAll() }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            if let result = try await group.next()! { return result }
            await closeAll()
            throw SFTPServiceError.operationFailed("SFTP transfer timed out")
        }
    }
}
