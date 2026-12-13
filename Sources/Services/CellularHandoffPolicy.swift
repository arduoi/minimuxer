internal import DeviceGatewayAPI
internal import MinimuxerCommon

enum RetainedTunnelProbeAction: Equatable {
    case reject
    case reuse
    case recover
}

enum ReadinessPreflightAction: Equatable {
    case probeRetainedTunnel
    case proceed
    case rejectUnreachable
}

enum CellularHandoffPolicy {
    static func readinessPreflightAction(
        peerReachable: Bool,
        isCellularPath: Bool,
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        pairingType: PairingProtocol
    ) -> ReadinessPreflightAction {
        if canProbeRetainedTunnel(
            isCellularPath: isCellularPath,
            isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
            connectionMode: connectionMode,
            pairingType: pairingType
        ) {
            // A successful fresh TCP check does not prove a retained CDTunnel.
            return .probeRetainedTunnel
        }
        return peerReachable ? .proceed : .rejectUnreachable
    }

    static func canProbeRetainedTunnel(
        isCellularPath: Bool,
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        pairingType: PairingProtocol
    ) -> Bool {
        isCellularPath
            && isEmbeddedTailscaleTransport
            && connectionMode == .remoteServer
            && pairingType == .rppairing
    }

    static func shouldResolveServicePortAfterFailedProbe(
        isCellularPath: Bool,
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        pairingType: PairingProtocol
    ) -> Bool {
        !canProbeRetainedTunnel(
            isCellularPath: isCellularPath,
            isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
            connectionMode: connectionMode,
            pairingType: pairingType
        )
    }

    static func shouldPreserveRemoteEndpoint(
        isCellularPath: Bool,
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        endpointIP: String,
        previousEndpointIP: String?,
        pairingType: PairingProtocol,
        hasMatchingCachedTunnel: Bool
    ) -> Bool {
        canProbeRetainedTunnel(
            isCellularPath: isCellularPath,
            isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
            connectionMode: connectionMode,
            pairingType: pairingType
        )
            && !endpointIP.isEmpty
            && endpointIP == previousEndpointIP
            && hasMatchingCachedTunnel
    }

    static func action(
        _ result: RetainedRPPairingTunnelProbeResult
    ) -> RetainedTunnelProbeAction {
        switch result {
        case .notAvailable: return .reject
        case .alive: return .reuse
        case .stale: return .recover
        }
    }
}
