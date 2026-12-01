//
//  SSHModels.swift
//  Bonk
//
//  Created by Joy Liam on 2026/5/25.
//

import Foundation
import NIOCore

// MARK: - Connection Configuration

public struct SSHConnectionConfig: Sendable, Hashable {
    public let host: String
    public let port: UInt16
    public let username: String
    public let authMethod: SSHAuthMethod
    /// Optional OpenSSH ProxyJump target.
    public let jumpHost: SSHJumpHostConfig?
    public let maxReconnectAttempts: Int
    public let baseReconnectDelay: Duration
    /// VNext — per-endpoint algorithm overrides for legacy hosts (T3.1). Nil = system defaults.
    public let algorithmRequirements: SSHAlgorithmRequirements?
    /// Bypass ControlMaster on retry to avoid stale master
    public let bypassControlMaster: Bool
    // /  generation —  SessionManager → SSHNetworkService → OpenSSHBackend → PTYSession， Attempt
    public let generation: UUID?

    public init(
        host: String,
        port: UInt16 = 22,
        username: String,
        authMethod: SSHAuthMethod,
        jumpHost: SSHJumpHostConfig? = nil,
        maxReconnectAttempts: Int = 5,
        baseReconnectDelay: Duration = .seconds(1),
        algorithmRequirements: SSHAlgorithmRequirements? = nil,
        bypassControlMaster: Bool = false,
        generation: UUID? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.jumpHost = jumpHost
        self.maxReconnectAttempts = maxReconnectAttempts
        self.baseReconnectDelay = baseReconnectDelay
        self.algorithmRequirements = algorithmRequirements
        self.bypassControlMaster = bypassControlMaster
        self.generation = generation
    }
}

/// Jump host parameters consumed by OpenSSH `ProxyJump`.
///
/// Kept separate from the SwiftData `JumpHost` model so connection services
/// can also use ephemeral jump settings (for example imported SSH config).
public struct SSHJumpHostConfig: Sendable, Hashable {
    public let host: String
    public let port: UInt16
    public let username: String
    public let authMethod: SSHAuthMethod?

    public init(
        host: String,
        port: UInt16 = 22,
        username: String,
        authMethod: SSHAuthMethod? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
    }
}

public enum SSHPortForwardType: Sendable, Hashable {
    case local
    case remote
    case dynamic
}

public struct SSHPortForwardConfiguration: Sendable, Hashable {
    public let type: SSHPortForwardType
    public let localHost: String
    public let localPort: Int
    public let remoteHost: String
    public let remotePort: Int

    public init(
        type: SSHPortForwardType,
        localHost: String,
        localPort: Int,
        remoteHost: String,
        remotePort: Int
    ) {
        self.type = type
        self.localHost = localHost
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
    }
}

// MARK: - Authentication Method

public enum SSHAuthMethod: Sendable, Hashable {
    case password(String)
    case privateKey(pemString: String)
    case certificate(privateKeyPEM: String, certificatePEM: String)
    /// Secure Enclave P256 key (Touch ID / password required)
    case secureEnclaveKey(keyTag: String)
}

// MARK: - Connection State (legacy, kept for color/isConnected)

public enum SSHConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int, maxAttempts: Int)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var colorName: String {
        switch self {
        case .connected: "green"
        case .connecting, .reconnecting: "yellow"
        case .disconnected: "gray"
        }
    }
}

// VNext — fine-grained phase for UI binding (Transport ≠ Terminal)
public enum SSHConnectionPhase: Sendable, Equatable {
    case idle
    case resolving
    case connectingTransport
    case negotiatingSSH
    case authenticating // /KbdInteractive ， ready
    case fallbacking(destination: SSHBackendType) // Hybrid: Native→Compatibility
    case openingChannel
    case openingPTY // PTY ，ready gate
    case ready // SSH usable, PTY-agnostic (SFTP/Exec may use without PTY)
    case failed(String)
    case reconnecting(attempt: Int, maxAttempts: Int)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isConnecting: Bool {
        switch self {
        case .resolving, .connectingTransport, .negotiatingSSH, .authenticating, .fallbacking, .openingChannel, .openingPTY: return true
        default: return false
        }
    }

    public var isFallbacking: Bool {
        if case .fallbacking = self { return true }
        return false
    }
}

// Terminal is a feature on top of SSH, not the session itself
public enum TerminalState: Sendable, Equatable {
    case idle
    case waitingPTY
    case ready
    case closed
}

// Service → SessionManager event bus (unifies Native/OpenSSH)
public enum SSHServiceEvent: Sendable {
    case transportConnected
    case handshakeCompleted
    case authSucceeded
    case channelOpened
    case ptyReady
    case failed(Error)
}

// MARK: - Host Key Fingerprint

public struct SSHHostFingerprint: Sendable, Hashable, Codable {
    public let hash: String

    public init(hash: String) {
        self.hash = hash
    }
}

// MARK: - Host Key Store Protocol

/// The native/SFTP view of host-key trust.
///
/// Both operations throw deliberately. "The store could not be read" and "there
/// is no pin for this host" are different facts; collapsing them into a `nil`
/// pin turns a broken store into a first-contact TOFU, which would accept the
/// key of whoever answered. Every implementation must fail closed.
public protocol SSHHostKeyStore: Sendable {
    func knownFingerprint(for host: String, port: UInt16) async throws -> SSHHostFingerprint?
    func saveFingerprint(_ fingerprint: SSHHostFingerprint, for host: String, port: UInt16) async throws
}

public enum SSHHostKeyStoreError: Error, LocalizedError, Equatable {
    case unavailable
    case corruptRecord(reason: String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "the host-key trust store could not be opened"
        case let .corruptRecord(reason): "the stored host-key record is corrupt: \(reason)"
        }
    }
}

// MARK: - Errors

public enum SSHServiceError: Error, Sendable, LocalizedError {
    case alreadyConnected
    case notConnected
    case hostKeyMismatch(expected: String, received: String)
    case connectionFailed(String)
    case reconnectExhausted(attempts: Int)

    public var errorDescription: String? {
        switch self {
        case .alreadyConnected:
            "Already connected to this host."
        case .notConnected:
            "Not connected to any host."
        case let .hostKeyMismatch(expected, received):
            "Host key mismatch!\nExpected: \(expected)\nReceived: \(received)\n"
                + "The host key may have changed, or this could be a man-in-the-middle attack."
        case let .connectionFailed(reason):
            "Connection failed: \(reason)"
        case let .reconnectExhausted(attempts):
            "Reconnection failed after \(attempts) attempts."
        }
    }
}

// MARK: - Connection-death error classification

/// Classifies errors indicating that the underlying SSH transport or channel is dead
/// (e.g. idle timeout, NAT expiration, network change, sleep/wake).
/// These should trigger recovery rather than displaying raw modal errors.
public enum SSHChannelLostError {
    /// Identifies whether the error represents a lost SSH connection or dead channel.
    /// Note: "NIOCore.ChannelError error 5" corresponds to `.outputClosed`.
    public static func isChannelLost(_ error: Error) -> Bool {
        if let channelError = error as? ChannelError {
            switch channelError {
            case .ioOnClosedChannel, .alreadyClosed, .outputClosed, .inputClosed, .eof:
                return true
            default:
                return false
            }
        }
        if let posixError = error as? POSIXError {
            switch posixError.code {
            case .EPIPE, .ECONNRESET, .ENOTCONN, .ETIMEDOUT, .EBADF:
                return true
            default:
                break
            }
        }
        if case .notConnected = error as? SSHServiceError {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == "NIOCore.ChannelError" {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EPIPE) || nsError.code == Int(ECONNRESET)) {
            return true
        }
        return false
    }
}

