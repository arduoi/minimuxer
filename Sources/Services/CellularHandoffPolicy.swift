internal import DeviceGatewayAPI
internal import MinimuxerCommon

enum RetainedTunnelProbeAction: Equatable {
    case reject
    case reuse
    case recover
    case preserve
}

enum ReadinessPreflightAction: Equatable {
    case probeRetainedTunnel
    case proceed
    case rejectUnreachable
}

enum RemoteEndpointRefreshAction: Equatable {
    case update
    case preserveForLiveProbe
    case clear
}

enum CellularHandoffPolicy {
    static func canRetainExistingTunnel(
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        pairingType: PairingProtocol
    ) -> Bool {
        isEmbeddedTailscaleTransport
            && connectionMode == .remoteServer
            && pairingType == .rppairing
    }

    static func shouldCheckRetainedTunnelBeforePortResolution(
        tcpProbeSucceeded: Bool,
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        pairingType: PairingProtocol
    ) -> Bool {
        !tcpProbeSucceeded && canRetainExistingTunnel(
            isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
            connectionMode: connectionMode,
            pairingType: pairingType
        )
    }

    static func readinessPreflightAction(
        peerReachable: Bool,
        isCellularPath: Bool,
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        pairingType: PairingProtocol,
        hasMatchingCachedTunnel: Bool = false
    ) -> ReadinessPreflightAction {
        if canProbeRetainedTunnel(
            isCellularPath: isCellularPath,
            isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
            connectionMode: connectionMode,
            pairingType: pairingType
        ) || (!peerReachable
            && hasMatchingCachedTunnel
            && canRetainExistingTunnel(
                isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
                connectionMode: connectionMode,
                pairingType: pairingType
            )) {
            // A successful TCP probe does not prove a retained CDTunnel. A
            // matching tunnel can still be checked during a transitional path.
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
            && canRetainExistingTunnel(
                isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
                connectionMode: connectionMode,
                pairingType: pairingType
            )
    }

    static func shouldResolveServicePortAfterFailedProbe(
        isCellularPath: Bool,
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        pairingType: PairingProtocol,
        hasMatchingCachedTunnel: Bool = false
    ) -> Bool {
        !hasMatchingCachedTunnel && !canProbeRetainedTunnel(
            isCellularPath: isCellularPath,
            isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
            connectionMode: connectionMode,
            pairingType: pairingType
        )
    }

    static func shouldPreserveRemoteEndpoint(
        isEmbeddedTailscaleTransport: Bool,
        connectionMode: DeviceConnectionMode,
        endpointIP: String,
        previousEndpointIP: String?,
        pairingType: PairingProtocol,
        hasMatchingCachedTunnel: Bool
    ) -> Bool {
        canRetainExistingTunnel(
            isEmbeddedTailscaleTransport: isEmbeddedTailscaleTransport,
            connectionMode: connectionMode,
            pairingType: pairingType
        )
            && !endpointIP.isEmpty
            && endpointIP == previousEndpointIP
            && hasMatchingCachedTunnel
    }

    static func remoteEndpointRefreshAction(
        isReachable: Bool,
        preserveForLiveProbe: Bool
    ) -> RemoteEndpointRefreshAction {
        if isReachable { return .update }
        return preserveForLiveProbe ? .preserveForLiveProbe : .clear
    }

    static func shouldValidateEmbeddedTransportAfterProbe(
        _ result: DeviceConnectionProbeResult
    ) -> Bool {
        switch result {
        case .proxyUnavailable, .proxyAuthenticationFailed, .transportFailure:
            true
        case .reachable, .endpointUnreachable, .timedOut, .invalidConfiguration:
            false
        }
    }

    static func action(
        _ result: RetainedRPPairingTunnelProbeResult
    ) -> RetainedTunnelProbeAction {
        switch result {
        case .notAvailable: return .reject
        case .alive: return .reuse
        case .stale: return .recover
        case .transientFailure: return .preserve
        }
    }
}
