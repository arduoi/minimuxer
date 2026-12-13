import Dispatch
import Foundation

/// Runs gateway FFI work serially and queues invalidation behind active calls.
/// Cancellation of the awaiting Swift task does not stop a synchronous FFI call.
public final class GatewayFFIDispatcher: @unchecked Sendable {
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Bool>()

    public init(label: String) {
        queue = DispatchQueue(label: label)
        queue.setSpecific(key: queueKey, value: true)
    }

    public func perform<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard DispatchQueue.getSpecific(key: queueKey) != true else {
            throw GatewayFFIDispatcherError.reentrantOperation
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func enqueue(_ operation: @escaping @Sendable () -> Void) {
        queue.async(execute: operation)
    }
}

/// Identifies the exact configuration that produced a cached device tunnel.
/// Pairing material is deliberately not stored here; its generation changes
/// whenever the gateway loads or clears a pairing file.
public struct GatewayTunnelIdentity: Equatable, Sendable {
    public let endpointIP: String
    public let remotePairingPort: UInt16
    public let connectionConfigurationGeneration: UInt64
    public let pairingConfigurationGeneration: UInt64

    public init(
        endpointIP: String,
        remotePairingPort: UInt16,
        connectionConfigurationGeneration: UInt64,
        pairingConfigurationGeneration: UInt64
    ) {
        self.endpointIP = endpointIP
        self.remotePairingPort = remotePairingPort
        self.connectionConfigurationGeneration = connectionConfigurationGeneration
        self.pairingConfigurationGeneration = pairingConfigurationGeneration
    }
}

/// A retained RSD request may time out while the network path is changing.
/// Give only the same tunnel/configuration one additional bounded probe.
public enum RetainedRSDProbeRetryPolicy {
    public static let pathSettleDelayNanoseconds: UInt64 = 6_000_000_000

    public static func isDefinitivelyClosedAdapter(message: String) -> Bool {
        message.localizedCaseInsensitiveContains("adapter closed")
    }

    public static func isTransientTransportError(code: Int32, message: String) -> Bool {
        guard !isDefinitivelyClosedAdapter(message: message) else { return false }
        return code == 1 || code == 109 // IdeviceError.Socket / IdeviceError.Timeout
    }
}

public struct RetainedTunnelProbeRetryBudget: Equatable, Sendable {
    public let sessionID: UInt64
    public let identity: GatewayTunnelIdentity
    private var retryConsumed = false

    public init(sessionID: UInt64, identity: GatewayTunnelIdentity) {
        self.sessionID = sessionID
        self.identity = identity
    }

    public mutating func consumeRetry(sessionID: UInt64, identity: GatewayTunnelIdentity) -> Bool {
        guard !retryConsumed,
              self.sessionID == sessionID,
              self.identity == identity else {
            return false
        }
        retryConsumed = true
        return true
    }
}

private enum GatewayFFIDispatcherError: Error, Sendable {
    case reentrantOperation
}
