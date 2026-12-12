import Dispatch
import XCTest
@testable import GatewayFFIDispatcher

final class GatewayFFIDispatcherTests: XCTestCase {
    func testEndpointInvalidationWaitsForInFlightRSDRequest() async throws {
        let dispatcher = GatewayFFIDispatcher(label: "GatewayFFIDispatcherTests.RSD")
        let requestStarted = DispatchSemaphore(value: 0)
        let allowRequestToFinish = DispatchSemaphore(value: 0)
        let requestReturned = DispatchSemaphore(value: 0)
        let invalidationCompleted = DispatchSemaphore(value: 0)
        let invalidationRanDuringRequest = DispatchSemaphore(value: 0)

        let request = Task {
            try await dispatcher.perform {
                requestStarted.signal()
                _ = allowRequestToFinish.wait(timeout: .now() + 5)
                requestReturned.signal()
            }
        }
        defer { allowRequestToFinish.signal() }

        XCTAssertEqual(requestStarted.wait(timeout: .now() + 5), .success)
        request.cancel()
        dispatcher.enqueue {
            if requestReturned.wait(timeout: .now()) != .success {
                invalidationRanDuringRequest.signal()
            }
            invalidationCompleted.signal()
        }

        XCTAssertEqual(invalidationCompleted.wait(timeout: .now()), .timedOut)
        allowRequestToFinish.signal()
        try await request.value
        XCTAssertEqual(invalidationCompleted.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(invalidationRanDuringRequest.wait(timeout: .now()), .timedOut)
    }
}
