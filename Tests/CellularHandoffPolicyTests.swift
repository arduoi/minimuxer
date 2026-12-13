import XCTest
import DeviceGatewayAPI
import MinimuxerCommon
@testable import Minimuxer

final class CellularHandoffPolicyTests: XCTestCase {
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

    func testFailedRetainedRSDProbeRequiresSuccessfulRecoveryBeforeReadiness() {
        XCTAssertEqual(CellularHandoffPolicy.action(.stale), .recover)
        XCTAssertTrue(CellularHandoffPolicy.shouldVerifyRetainedTunnelAfterRecovery(
            canUseCellularTransport: false,
            retainedProbeAttempted: true,
            retainedTunnelVerified: false
        ))
        XCTAssertEqual(CellularHandoffPolicy.action(.alive), .reuse)
        XCTAssertEqual(CellularHandoffPolicy.action(.notAvailable), .reject)
        XCTAssertNotEqual(CellularHandoffPolicy.action(.notAvailable), .reuse)
        XCTAssertFalse(CellularHandoffPolicy.shouldVerifyRetainedTunnelAfterRecovery(
            canUseCellularTransport: true,
            retainedProbeAttempted: true,
            retainedTunnelVerified: true
        ))
    }
}
