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

private enum GatewayFFIDispatcherError: Error, Sendable {
    case reentrantOperation
}
