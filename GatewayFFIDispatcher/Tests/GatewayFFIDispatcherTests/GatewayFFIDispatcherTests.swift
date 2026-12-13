import Dispatch
import XCTest
@testable import GatewayFFIDispatcher

final class GatewayFFIDispatcherTests: XCTestCase {
    func testRetainedRSDRetryOnlyAllowsOneTransientRetryForSameSessionAndConfiguration() {
        let identity = GatewayTunnelIdentity(
            endpointIP: "100.64.0.12",
            remotePairingPort: 49152,
            connectionConfigurationGeneration: 7,
            pairingConfigurationGeneration: 3
        )
        var budget = RetainedTunnelProbeRetryBudget(sessionID: 2, identity: identity)

        XCTAssertTrue(RetainedRSDProbeRetryPolicy.isTransientTransportError(
            code: 1,
            message: "NetworkUnreachable, error: network path changing"
        ))
        XCTAssertTrue(RetainedRSDProbeRetryPolicy.isTransientTransportError(code: 109, message: "Operation Timeout"))
        XCTAssertFalse(RetainedRSDProbeRetryPolicy.isTransientTransportError(code: 13, message: "unexpected response"))
        XCTAssertTrue(RetainedRSDProbeRetryPolicy.isDefinitivelyClosedAdapter(
            message: "NetworkUnreachable, error: adapter closed"
        ))
        XCTAssertFalse(RetainedRSDProbeRetryPolicy.isTransientTransportError(
            code: 1,
            message: "NetworkUnreachable, error: adapter closed"
        ))

        XCTAssertFalse(budget.consumeRetry(sessionID: 3, identity: identity))
        XCTAssertFalse(budget.consumeRetry(
            sessionID: 2,
            identity: GatewayTunnelIdentity(
                endpointIP: "100.64.0.13",
                remotePairingPort: 49152,
                connectionConfigurationGeneration: 7,
                pairingConfigurationGeneration: 3
            )
        ))
        XCTAssertTrue(budget.consumeRetry(sessionID: 2, identity: identity))
        XCTAssertFalse(budget.consumeRetry(sessionID: 2, identity: identity))
    }

    func testTunnelIdentityRequiresSameEndpointAndPairingConfiguration() {
        let established = GatewayTunnelIdentity(
            endpointIP: "100.64.0.12",
            remotePairingPort: 49152,
            connectionConfigurationGeneration: 7,
            pairingConfigurationGeneration: 3
        )

        XCTAssertEqual(
            established,
            GatewayTunnelIdentity(
                endpointIP: "100.64.0.12",
                remotePairingPort: 49152,
                connectionConfigurationGeneration: 7,
                pairingConfigurationGeneration: 3
            )
        )
        XCTAssertNotEqual(
            established,
            GatewayTunnelIdentity(
                endpointIP: "100.64.0.13",
                remotePairingPort: 49152,
                connectionConfigurationGeneration: 7,
                pairingConfigurationGeneration: 3
            )
        )
        XCTAssertNotEqual(
            established,
            GatewayTunnelIdentity(
                endpointIP: "100.64.0.12",
                remotePairingPort: 49153,
                connectionConfigurationGeneration: 7,
                pairingConfigurationGeneration: 3
            )
        )
        XCTAssertNotEqual(
            established,
            GatewayTunnelIdentity(
                endpointIP: "100.64.0.12",
                remotePairingPort: 49152,
                connectionConfigurationGeneration: 8,
                pairingConfigurationGeneration: 3
            )
        )
        XCTAssertNotEqual(
            established,
            GatewayTunnelIdentity(
                endpointIP: "100.64.0.12",
                remotePairingPort: 49152,
                connectionConfigurationGeneration: 7,
                pairingConfigurationGeneration: 4
            )
        )
    }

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

    func testQueueContinuesAfterTimedOutFFIOperation() async throws {
        let dispatcher = GatewayFFIDispatcher(label: "GatewayFFIDispatcherTests.Timeout")
        let operationStarted = DispatchSemaphore(value: 0)
        let allowTimeoutReturn = DispatchSemaphore(value: 0)
        let timeoutReturned = DispatchSemaphore(value: 0)
        let nextOperationRan = DispatchSemaphore(value: 0)

        let timedOutOperation = Task {
            do {
                try await dispatcher.perform { () throws -> Void in
                    operationStarted.signal()
                    _ = allowTimeoutReturn.wait(timeout: .now() + 5)
                    throw SimulatedFFITimeout.expired
                }
            } catch SimulatedFFITimeout.expired {
                timeoutReturned.signal()
            } catch {
                XCTFail("Unexpected dispatcher error: \(error)")
            }
        }

        XCTAssertEqual(operationStarted.wait(timeout: .now() + 5), .success)
        dispatcher.enqueue {
            nextOperationRan.signal()
        }
        allowTimeoutReturn.signal()

        XCTAssertEqual(timeoutReturned.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(nextOperationRan.wait(timeout: .now() + 5), .success)
        await timedOutOperation.value
    }
}

private enum SimulatedFFITimeout: Error {
    case expired
}
