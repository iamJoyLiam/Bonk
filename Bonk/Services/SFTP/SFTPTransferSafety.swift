//
//  SFTPTransferSafety.swift
//  Bonk
//
//  Small, pure decisions shared by the upload paths. Each one exists because
//  the failure it prevents used to be implicit in a call site that no test
//  could observe.
//

import Foundation
import NIOConcurrencyHelpers

/// Keeps progress monotonic across a transport fallback.
///
/// A retry starts a transfer over from byte zero. Without this gate the UI can
/// move backwards from 60% to 0%, which reads as "upload failed again" even
/// when the retry is making progress. A final 1.0 is always accepted.
public struct SFTPProgressGate: Sendable {
    private let last = NIOLockedValueBox<Double>(0)

    public init() {}

    /// Whether `value` should be emitted.
    public func accept(_ value: Double) -> Bool {
        let clamped = min(max(value, 0), 1)
        return last.withLockedValue { current in
            if clamped < current, clamped < 1 { return false }
            current = max(current, clamped)
            return true
        }
    }

    public var current: Double { last.withLockedValue { $0 } }
}

/// Where a resumed upload should start after a pooled attempt left a `.part`.
public enum SFTPResumeDecision {
    /// Only a partial file is resumable. A full-size part is a completed
    /// transfer that still needs verifying, and an oversized one is corrupt.
    public static func offset(remoteSize: UInt64?, total: UInt64) -> UInt64 {
        guard let remoteSize, remoteSize > 0, remoteSize < total else { return 0 }
        return remoteSize
    }
}
