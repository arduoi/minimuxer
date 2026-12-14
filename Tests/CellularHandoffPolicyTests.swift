import XCTest
import DeviceGatewayAPI
import MinimuxerCommon
@testable import Minimuxer

private actor LifecycleGateCounter {
    private var active = 0
    private var maximumActive = 0

    func enter() {
        active += 1
        maximumActive = max(maximumActive, active)
    }

    func leave() { active -= 1 }
    func maximum() -> Int { maximumActive }
}

final class CellularHandoffPolicyTests: XCTestCase {
    func testAsyncLifecycleGateSerializesOverlappingTransitions() async {
        let gate = AsyncLifecycleGate()
        let counter = LifecycleGateCounter()

        let start = Task {
            await gate.acquire()
            await counter.enter()
            try? await Task.sleep(nanoseconds: 20_000_000)
            await counter.leave()
            await gate.release()
        }
        let stop = Task {
            await gate.acquire()
            await counter.enter()
            await counter.leave()
            await gate.release()
        }

        await start.value
        await stop.value
        let maximumActive = await counter.maximum()
        XCTAssertEqual(maximumActive, 1)
    }

    func testTransportProbeFailureIsDistinctFromEndpointFailure() {
        XCTAssertTrue(CellularHandoffPolicy.shouldValidateEmbeddedTransportAfterProbe(.proxyUnavailable))
        XCTAssertTrue(CellularHandoffPolicy.shouldValidateEmbeddedTransportAfterProbe(.proxyAuthenticationFailed))
        XCTAssertTrue(CellularHandoffPolicy.shouldValidateEmbeddedTransportAfterProbe(.transportFailure))
        XCTAssertFalse(CellularHandoffPolicy.shouldValidateEmbeddedTransportAfterProbe(.endpointUnreachable))
        XCTAssertFalse(CellularHandoffPolicy.shouldValidateEmbeddedTransportAfterProbe(.timedOut))
        XCTAssertFalse(CellularHandoffPolicy.shouldValidateEmbeddedTransportAfterProbe(.invalidConfiguration))
        XCTAssertFalse(CellularHandoffPolicy.shouldValidateEmbeddedTransportAfterProbe(.reachable))
    }

    func testOnlyEmbeddedRemotePairingMayProbeOnCellular() {
        XCTAssertTrue(CellularHandoffPolicy.canProbeRetainedTunnel(
            isCellularPath: true,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .remoteServer,
            pairingType: .rppairing
        ))

        XCTAssertFalse(CellularHandoffPolicy.canProbeRetainedTunnel(
            isCellularPath: false,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .remoteServer,
            pairingType: .rppairing
        ))
        XCTAssertFalse(CellularHandoffPolicy.canProbeRetainedTunnel(
            isCellularPath: true,
            isEmbeddedTailscaleTransport: false,
            connectionMode: .remoteServer,
            pairingType: .rppairing
        ))
        XCTAssertFalse(CellularHandoffPolicy.canProbeRetainedTunnel(
            isCellularPath: true,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .localVPN,
            pairingType: .rppairing
        ))
        XCTAssertFalse(CellularHandoffPolicy.canProbeRetainedTunnel(
            isCellularPath: true,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .remoteServer,
            pairingType: .lockdown
        ))

        XCTAssertFalse(CellularHandoffPolicy.shouldResolveServicePortAfterFailedProbe(
            isCellularPath: true,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .remoteServer,
            pairingType: .rppairing
        ))
        XCTAssertTrue(CellularHandoffPolicy.shouldResolveServicePortAfterFailedProbe(
            isCellularPath: false,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .remoteServer,
            pairingType: .rppairing
        ))
    }

    func testCellularRequiresRetainedProbeEvenWhenTcpProbeSucceeds() {
        let preflight = CellularHandoffPolicy.readinessPreflightAction(
            peerReachable: true,
            isCellularPath: true,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .remoteServer,
            pairingType: .rppairing
        )

        XCTAssertEqual(preflight, .probeRetainedTunnel)
        XCTAssertEqual(CellularHandoffPolicy.action(.notAvailable), .reject)

        XCTAssertEqual(
            CellularHandoffPolicy.readinessPreflightAction(
                peerReachable: true,
                isCellularPath: false,
                isEmbeddedTailscaleTransport: true,
                connectionMode: .remoteServer,
                pairingType: .rppairing
            ),
            .proceed
        )
        XCTAssertEqual(
            CellularHandoffPolicy.readinessPreflightAction(
                peerReachable: false,
                isCellularPath: false,
                isEmbeddedTailscaleTransport: true,
                connectionMode: .remoteServer,
                pairingType: .rppairing
            ),
            .rejectUnreachable
        )
    }

    func testEndpointPreservationRequiresSameAddressAndMatchingCachedTunnel() {
        let common = (
            isEmbeddedTailscaleTransport: true,
            connectionMode: DeviceConnectionMode.remoteServer,
            endpointIP: "100.64.0.12",
            previousEndpointIP: Optional("100.64.0.12"),
            pairingType: PairingProtocol.rppairing,
            hasMatchingCachedTunnel: true
        )

        XCTAssertTrue(CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
            isEmbeddedTailscaleTransport: common.isEmbeddedTailscaleTransport,
            connectionMode: common.connectionMode,
            endpointIP: common.endpointIP,
            previousEndpointIP: common.previousEndpointIP,
            pairingType: common.pairingType,
            hasMatchingCachedTunnel: common.hasMatchingCachedTunnel
        ))
        XCTAssertFalse(CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
            isEmbeddedTailscaleTransport: common.isEmbeddedTailscaleTransport,
            connectionMode: common.connectionMode,
            endpointIP: common.endpointIP,
            previousEndpointIP: "100.64.0.13",
            pairingType: common.pairingType,
            hasMatchingCachedTunnel: common.hasMatchingCachedTunnel
        ))
        // A generation mismatch makes the cached identity ineligible, even
        // when the endpoint address itself has not changed.
        XCTAssertFalse(CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
            isEmbeddedTailscaleTransport: common.isEmbeddedTailscaleTransport,
            connectionMode: common.connectionMode,
            endpointIP: common.endpointIP,
            previousEndpointIP: common.previousEndpointIP,
            pairingType: common.pairingType,
            hasMatchingCachedTunnel: false
        ))
    }

    func testTransientPathPreservesMatchingTunnelBeforeLiveProbe() {
        // Models TCP 49152 refusing while the current Embedded Tailscale
        // Remote Pairing CDTunnel still matches the configured endpoint.
        let isCellularOnlyPath = false
        let eligible = (
            isEmbeddedTailscaleTransport: true,
            connectionMode: DeviceConnectionMode.remoteServer,
            endpointIP: "100.90.1.60",
            pairingType: PairingProtocol.rppairing
        )

        // The strict path gate still governs starting a new session, but not
        // inspecting an already-matching tunnel after a refused TCP probe.
        XCTAssertFalse(CellularHandoffPolicy.canProbeRetainedTunnel(
            isCellularPath: isCellularOnlyPath,
            isEmbeddedTailscaleTransport: eligible.isEmbeddedTailscaleTransport,
            connectionMode: eligible.connectionMode,
            pairingType: eligible.pairingType
        ))
        XCTAssertTrue(CellularHandoffPolicy.shouldCheckRetainedTunnelBeforePortResolution(
            tcpProbeSucceeded: false,
            isEmbeddedTailscaleTransport: eligible.isEmbeddedTailscaleTransport,
            connectionMode: eligible.connectionMode,
            pairingType: eligible.pairingType
        ))

        let hasMatchingCachedTunnel = true
        XCTAssertFalse(CellularHandoffPolicy.shouldResolveServicePortAfterFailedProbe(
            isCellularPath: isCellularOnlyPath,
            isEmbeddedTailscaleTransport: eligible.isEmbeddedTailscaleTransport,
            connectionMode: eligible.connectionMode,
            pairingType: eligible.pairingType,
            hasMatchingCachedTunnel: hasMatchingCachedTunnel
        ))
        let preserveEndpoint = CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
            isEmbeddedTailscaleTransport: eligible.isEmbeddedTailscaleTransport,
            connectionMode: eligible.connectionMode,
            endpointIP: eligible.endpointIP,
            previousEndpointIP: eligible.endpointIP,
            pairingType: eligible.pairingType,
            hasMatchingCachedTunnel: hasMatchingCachedTunnel
        )
        XCTAssertTrue(preserveEndpoint)
        XCTAssertEqual(
            CellularHandoffPolicy.remoteEndpointRefreshAction(
                isReachable: false,
                preserveForLiveProbe: preserveEndpoint
            ),
            .preserveForLiveProbe
        )
        XCTAssertEqual(
            CellularHandoffPolicy.readinessPreflightAction(
                peerReachable: false,
                isCellularPath: isCellularOnlyPath,
                isEmbeddedTailscaleTransport: eligible.isEmbeddedTailscaleTransport,
                connectionMode: eligible.connectionMode,
                pairingType: eligible.pairingType,
                hasMatchingCachedTunnel: hasMatchingCachedTunnel
            ),
            .probeRetainedTunnel
        )
    }

    func testColdStartOnCellularWithoutRetainedSessionIsRejected() {
        let preflight = CellularHandoffPolicy.readinessPreflightAction(
            peerReachable: false,
            isCellularPath: true,
            isEmbeddedTailscaleTransport: true,
            connectionMode: .remoteServer,
            pairingType: .rppairing,
            hasMatchingCachedTunnel: false
        )

        XCTAssertEqual(preflight, .probeRetainedTunnel)
        XCTAssertEqual(CellularHandoffPolicy.action(.notAvailable), .reject)
        XCTAssertEqual(
            CellularHandoffPolicy.remoteEndpointRefreshAction(
                isReachable: false,
                preserveForLiveProbe: false
            ),
            .clear
        )
    }

    func testFailedRetainedRSDProbeDistinguishesDeadFromTransientSession() {
        XCTAssertEqual(CellularHandoffPolicy.action(.stale), .recover)
        XCTAssertEqual(CellularHandoffPolicy.action(.alive), .reuse)
        XCTAssertEqual(CellularHandoffPolicy.action(.notAvailable), .reject)
        XCTAssertEqual(CellularHandoffPolicy.action(.transientFailure), .preserve)
        XCTAssertNotEqual(CellularHandoffPolicy.action(.transientFailure), .recover)
        XCTAssertNotEqual(CellularHandoffPolicy.action(.notAvailable), .reuse)
    }
}
