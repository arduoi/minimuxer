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

    func testEndpointPreservationRequiresSameAddressAndMatchingCachedTunnel() {
        let common = (
            isCellularPath: true,
            isEmbeddedTailscaleTransport: true,
            connectionMode: DeviceConnectionMode.remoteServer,
            endpointIP: "100.64.0.12",
            previousEndpointIP: Optional("100.64.0.12"),
            pairingType: PairingProtocol.rppairing,
            hasMatchingCachedTunnel: true
        )

        XCTAssertTrue(CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
            isCellularPath: common.isCellularPath,
            isEmbeddedTailscaleTransport: common.isEmbeddedTailscaleTransport,
            connectionMode: common.connectionMode,
            endpointIP: common.endpointIP,
            previousEndpointIP: common.previousEndpointIP,
            pairingType: common.pairingType,
            hasMatchingCachedTunnel: common.hasMatchingCachedTunnel
        ))
        XCTAssertFalse(CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
            isCellularPath: common.isCellularPath,
            isEmbeddedTailscaleTransport: common.isEmbeddedTailscaleTransport,
            connectionMode: common.connectionMode,
            endpointIP: common.endpointIP,
            previousEndpointIP: "100.64.0.13",
            pairingType: common.pairingType,
            hasMatchingCachedTunnel: common.hasMatchingCachedTunnel
        ))
        XCTAssertFalse(CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
            isCellularPath: common.isCellularPath,
            isEmbeddedTailscaleTransport: common.isEmbeddedTailscaleTransport,
            connectionMode: common.connectionMode,
            endpointIP: common.endpointIP,
            previousEndpointIP: common.previousEndpointIP,
            pairingType: common.pairingType,
            hasMatchingCachedTunnel: false
        ))
    }

    func testOnlyFailedMatchingProbeAllowsNormalRecovery() {
        XCTAssertEqual(CellularHandoffPolicy.action(.stale), .recover)
        XCTAssertEqual(CellularHandoffPolicy.action(.alive), .reuse)
        XCTAssertEqual(CellularHandoffPolicy.action(.notAvailable), .reject)
    }
}
