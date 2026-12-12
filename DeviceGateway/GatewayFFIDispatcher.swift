import Dispatch
import Foundation
import MinimuxerCommon

/// Runs gateway FFI work serially and queues invalidation behind active calls.
/// Cancellation of the awaiting Swift task does not stop a synchronous FFI call.
package final class GatewayFFIDispatcher: @unchecked Sendable {
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Bool>()

    package init(label: String) {
        queue = DispatchQueue(label: label)
        queue.setSpecific(key: queueKey, value: true)
    }

    package func perform<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard DispatchQueue.getSpecific(key: queueKey) != true else {
            throw GatewayFFIDispatcherError.reentrantOperation
        }
        return try await withFFIDispatch(on: queue, operation)
    }

    package func enqueue(_ operation: @escaping @Sendable () -> Void) {
        queue.async(execute: operation)
    }
}

private enum GatewayFFIDispatcherError: Error, Sendable {
    case reentrantOperation
}
