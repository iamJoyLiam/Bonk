//
//  SSHHardTimeout.swift
//  Bonk
//
//  A genuinely hard timeout.
//
//  `withThrowingTimeout` uses `withThrowingTaskGroup`, which *awaits all child
//  tasks* before returning and only *requests* cooperative cancellation
//  (`cancelAll`). A child that does not check `Task.isCancelled`, or a hung
//  `waitForExit`/`waitpid`/EventLoopFuture/`AsyncStream`, defeats it.
//
//  This version uses `withCheckedThrowingContinuation`, resumes exactly once,
//  returns at the first outcome, cancels the operation task, and runs `onCancel`
//  to force-complete the underlying primitive (close a process / socket /
//  channel / stream). It does not wait for the operation to finish.
//

import Foundation
import NIOConcurrencyHelpers

func withHardTimeout<T: Sendable>(
    _ timeout: Duration,
    onCancel: @Sendable @escaping () async -> Void = {},
    operation: @Sendable @escaping () async throws -> T
) async throws -> T {
    let once = NIOLockedValueBox<Bool>(false)
    func resumeOnce(_ body: @escaping () -> Void) {
        let win = once.withLockedValue { taken -> Bool in
            if taken { return false }
            taken = true
            return true
        }
        if win { body() }
    }

    let timeoutError = SSHTimeoutError()

    return try await withCheckedThrowingContinuation { cont in
        let operationTask = Task {
            do {
                let value = try await operation()
                resumeOnce { cont.resume(returning: value) }
            } catch {
                resumeOnce { cont.resume(throwing: error) }
            }
        }

        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            let shouldTimeout = once.withLockedValue { taken -> Bool in
                if taken { return false }
                taken = true
                return true
            }
            guard shouldTimeout else { return }
            operationTask.cancel()
            await onCancel()
            cont.resume(throwing: timeoutError)
        }

        Task {
            // Keep `operationTask`/`timeoutTask` retained; cancel the loser.
            _ = await operationTask.result
            timeoutTask.cancel()
        }
    }
}
