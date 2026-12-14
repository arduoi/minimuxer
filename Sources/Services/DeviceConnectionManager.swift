//
//  DeviceConnectionManager.swift
//  Minimuxer
//
//  Created by Magesh K on 16/08/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
internal import MinimuxerCommon
internal import DeviceGatewayAPI

struct RemoteEndpointPreservationDiagnostics: Sendable {
    let retainedTunnelCheckPerformed: Bool
    let hasMatchingCachedTunnel: Bool
    let preserveEndpoint: Bool
    let reason: String
}

actor DeviceConnectionManager {
    let deviceProvider: DeviceProvider
    var gateway: any DeviceGatewayAPI {
        deviceProvider.gateway
    }

    private var interfacesCache: Set<NetInfo> = []
    private var connectionConfigCache: ConnectionConfigBinding?
    private var connectionConfigurationGeneration: UInt64 = 0
    private var latestRefreshID: UInt64 = 0
    private var lastConnectionMode: DeviceConnectionMode? = nil
    private var remoteEndpointPreservationDiagnostics = RemoteEndpointPreservationDiagnostics(
        retainedTunnelCheckPerformed: false,
        hasMatchingCachedTunnel: false,
        preserveEndpoint: false,
        reason: "not evaluated"
    )
    
    // local vpn params
    var vpnIface: TunnelNetInfo?
    var reportedPeerIp: String?
    var derivedPeerIp: String?
    var derivedPeerSubnetMask: String?
    var isDerivedPeerIpReachable = false
    var overridePeerIp: String?
    var isOverridePeerIpReachable = false

    // remote server params
    var remoteServerIp: String?
    var isRemoteServerIpReachable = false

    private let lock = NSLock()
    private nonisolated(unsafe) var cachedDeviceProbeTimeout: Int

    nonisolated var deviceProbeTimeout: Int {
        get { lock.withLock { cachedDeviceProbeTimeout } }
        set { lock.withLock { cachedDeviceProbeTimeout = newValue } }
    }

    init(deviceProvider: DeviceProvider, deviceProbeTimeout: Int = MinimuxerConstants.defaultTCPProbeTimeoutMs) {
        self.deviceProvider = deviceProvider
        self.cachedDeviceProbeTimeout = deviceProbeTimeout
    }

    func bindConnectionConfig(_ binding: ConnectionConfigBinding) {
        connectionConfigurationGeneration &+= 1
        connectionConfigCache = binding
        remoteEndpointPreservationDiagnostics = RemoteEndpointPreservationDiagnostics(
            retainedTunnelCheckPerformed: false,
            hasMatchingCachedTunnel: false,
            preserveEndpoint: false,
            reason: "connection configuration rebound"
        )
        // ensure started if not started already
        let connectionMode = binding.getConnectionMode()
        verboseLog("""
        [minimuxer] [iface] preferred connection mode set in binding
          • mode: .\(connectionMode) 
          • overrideTunnelPeerIp: \(binding.getOverrideTunnelPeerIp()) 
          • remoteServerIp: \(binding.getRemoteServerIp()) 
        
        """)
    }
    
    func getPreferredConnectionMode() -> DeviceConnectionMode {
        connectionConfigCache?.getConnectionMode() ?? .notConfigured
    }

    func isEmbeddedTailscaleTransportEnabled() -> Bool {
        connectionConfigCache?.isEmbeddedTailscaleTransport() ?? false
    }

    func endpointPreservationDiagnostics() -> RemoteEndpointPreservationDiagnostics {
        remoteEndpointPreservationDiagnostics
    }

    func recordRemoteEndpointReachable() {
        guard getPreferredConnectionMode() == .remoteServer else { return }
        isRemoteServerIpReachable = true
        connectionConfigCache?.setRemoteReachable(true)
    }

    func prepareForEmbeddedTransportReadiness() async throws -> Bool {
        guard let prepare = connectionConfigCache?.prepareForEmbeddedTransportReadiness else {
            return false
        }
        return try await prepare()
    }

    func markEmbeddedTransportNeedsValidation() async {
        guard connectionConfigCache?.isEmbeddedTailscaleTransport() == true,
              let pathDidChange = connectionConfigCache?.embeddedTransportPathDidChange else {
            return
        }
        await pathDidChange()
    }

    private func tcpProbe(_ ip: String?, resolveServicePort: Bool = true) async -> Bool {
        guard let ip, !ip.isEmpty else {
            debugLog("[minimuxer] [iface] tcpProbe skipped — IP is nil or empty")
            return false
        }
        let probeRefreshID = latestRefreshID
        let probeGeneration = connectionConfigurationGeneration
        let currentProtocol = gateway.pairingFileType
        let currentPort = gateway.servicePort
        let probeResult = gateway.probeDeviceConnection(ip: ip, port: currentPort, timeoutMs: deviceProbeTimeout)
        var reachable = probeResult.isReachable

        if !reachable, resolveServicePort, let resolver = connectionConfigCache?.resolveServicePort {
            let current = ServicePort(protocolType: currentProtocol, port: currentPort)
            let resolved = await resolver(current)
            guard probeRefreshID == latestRefreshID,
                  probeGeneration == connectionConfigurationGeneration,
                  gateway.pairingFileType == currentProtocol,
                  gateway.servicePort == currentPort else {
                return false
            }

            if resolved.port != currentPort {
                let newPortResult = gateway.probeDeviceConnection(
                    ip: ip,
                    port: resolved.port,
                    timeoutMs: deviceProbeTimeout
                )
                if newPortResult.isReachable {
                    guard probeRefreshID == latestRefreshID,
                  probeGeneration == connectionConfigurationGeneration,
                          gateway.pairingFileType == currentProtocol,
                          gateway.servicePort == currentPort else {
                        return false
                    }
                    gateway.setPort(resolved.port, for: currentProtocol)
                    reachable = true
                }
            }
        }
        debugLog("[minimuxer] [iface] tcpProbe \(ip):\(gateway.servicePort) (protocol: .\(gateway.pairingFileType)) -> \(reachable ? "reachable" : "unreachable")")
        return reachable
    }

    private func retryTCPProbeAfterServicePortResolution(_ ip: String?) async -> Bool {
        guard let ip, !ip.isEmpty,
              let resolver = connectionConfigCache?.resolveServicePort
        else {
            return false
        }

        let probeRefreshID = latestRefreshID
        let probeGeneration = connectionConfigurationGeneration
        let currentProtocol = gateway.pairingFileType
        let currentPort = gateway.servicePort
        let resolved = await resolver(ServicePort(protocolType: currentProtocol, port: currentPort))
        guard probeRefreshID == latestRefreshID,
                  probeGeneration == connectionConfigurationGeneration,
              gateway.pairingFileType == currentProtocol,
              gateway.servicePort == currentPort,
              resolved.port != currentPort else {
            return false
        }

        let result = gateway.probeDeviceConnection(
            ip: ip,
            port: resolved.port,
            timeoutMs: deviceProbeTimeout
        )
        let reachable = result.isReachable
        if reachable {
            guard probeRefreshID == latestRefreshID,
                  probeGeneration == connectionConfigurationGeneration,
                  gateway.pairingFileType == currentProtocol,
                  gateway.servicePort == currentPort else {
                return false
            }
            gateway.setPort(resolved.port, for: currentProtocol)
            debugLog("[minimuxer] [iface] service-port retry reached \(ip):\(resolved.port)")
        }
        return reachable
    }

    @discardableResult
    func refresh(quietScan: Bool = false, isCellularPath: Bool = false) async -> Bool {
        latestRefreshID &+= 1
        let refreshID = latestRefreshID
        let refreshGeneration = connectionConfigurationGeneration
        let connectionMode = getPreferredConnectionMode()
        defer {
            if refreshID == latestRefreshID,
               refreshGeneration == connectionConfigurationGeneration {
                lastConnectionMode = connectionMode
            }
        }

        switch connectionMode {
            case .notConfigured:
                debugLog("[minimuxer] [iface] connection mode not configured. skipping refresh...")
                return false
            
            case .localVPN:
                remoteEndpointPreservationDiagnostics = RemoteEndpointPreservationDiagnostics(
                    retainedTunnelCheckPerformed: false,
                    hasMatchingCachedTunnel: false,
                    preserveEndpoint: false,
                    reason: "local VPN connection mode"
                )
                // cache last state in locals
                let lastInterfacesCache = interfacesCache
                let lastVpnIface = vpnIface
                let lastReportedPeer = reportedPeerIp
                let lastDerivedPeer = derivedPeerIp
                let lastDerivedPeerMask = derivedPeerSubnetMask
                let lastOverrideIp = overridePeerIp
                let lastIsDerivedPeerIpReachable = isDerivedPeerIpReachable
                let lastIsOverridePeerIpReachable = isOverridePeerIpReachable
                let currentInterfaces = NetworkIfaceScanner.scan(quiet: quietScan)
                let (resolvedTunnel, candidatePeer, isDerivedReachable) = await resolveLocalVPNTunnel(from: currentInterfaces)
                let rawOverrideIp = connectionConfigCache?.getOverrideTunnelPeerIp()
                let currentOverrideIp = (rawOverrideIp?.isEmpty ?? true) ? nil : rawOverrideIp
                let isCurrentOverrideReachable = await tcpProbe(currentOverrideIp)
                guard refreshID == latestRefreshID,
                      refreshGeneration == connectionConfigurationGeneration,
                      connectionConfigCache?.getConnectionMode() == connectionMode,
                      connectionConfigCache?.getOverrideTunnelPeerIp() == rawOverrideIp else {
                    return false
                }

                interfacesCache = currentInterfaces
                vpnIface = resolvedTunnel
                reportedPeerIp = resolvedTunnel?.linkLayerDestinationIP?.v4?.host
                derivedPeerIp = candidatePeer?.ip
                derivedPeerSubnetMask = candidatePeer?.mask
                isDerivedPeerIpReachable = isDerivedReachable
                overridePeerIp = currentOverrideIp
                isOverridePeerIpReachable = isCurrentOverrideReachable
            
                let isOverrideIpUnchanged = lastOverrideIp == overridePeerIp
                let isDerivedIpUnchanged = lastDerivedPeer == derivedPeerIp && lastDerivedPeerMask == derivedPeerSubnetMask
                let isReportedIpUnchanged = lastReportedPeer == reportedPeerIp
                if lastConnectionMode == connectionMode &&
                    lastInterfacesCache == interfacesCache &&
                    isOverrideIpUnchanged && isDerivedIpUnchanged && isReportedIpUnchanged &&
                    lastIsDerivedPeerIpReachable == isDerivedPeerIpReachable &&
                    lastIsOverridePeerIpReachable == isOverridePeerIpReachable
                {
                    debugLog("[minimuxer] [iface] no interface state changes detected, skipping refresh")
                    return false
                }
                
                // continue updating
                debugLog("[minimuxer] [iface] using the first uTun vpn interface info")
                // set states for this mode
                // NOTE: we do not alter user configured remote override peer IP
                connectionConfigCache?.setTunnelIfaceIp(vpnIface?.interfaceAddresses.v4.first?.host)
                connectionConfigCache?.setTunnelIfaceSubnetMask(vpnIface?.interfaceAddresses.v4.first?.mask)
                connectionConfigCache?.setTunnelPeerIp(derivedPeerIp)
                connectionConfigCache?.setTunnelPeerSubnetMask(derivedPeerSubnetMask)
                connectionConfigCache?.setTunnelPeerReachable(isDerivedPeerIpReachable)
                connectionConfigCache?.setOverrideTunnelPeerReachable(isOverridePeerIpReachable)
                // clear auto discovered reachability state
                connectionConfigCache?.setRemoteReachable(false)
            
                debugLog("""
                [minimuxer] [iface] refresh - rescan routes
                  • mode: .\(connectionMode)
                  • local iface count: \(interfacesCache.count)
                  • probable-vpn host: \(vpnIface?.interfaceAddresses.v4.first?.host ?? "nil")
                  • probable-vpn mask: \(vpnIface?.interfaceAddresses.v4.first?.mask ?? "nil")
                  • probable-vpn destination gateway IP: \(reportedPeerIp ?? "nil")
                  • probable-vpn derived peer IP: \(derivedPeerIp ?? "nil")
                  • probable-vpn derived peer mask: \(derivedPeerSubnetMask ?? "nil")
                  • override peer IP: \(overridePeerIp ?? "nil")
                  • override peer reachable: \(isOverridePeerIpReachable)
                
                """)
                return true

            case .remoteServer:
                let rawServerIp = connectionConfigCache?.getRemoteServerIp()
                let serverIp = (rawServerIp?.isEmpty ?? true) ? nil : rawServerIp
                let embeddedTailscaleTransport = connectionConfigCache?.isEmbeddedTailscaleTransport() == true

                if embeddedTailscaleTransport {
                    guard refreshID == latestRefreshID,
                      refreshGeneration == connectionConfigurationGeneration,
                          connectionConfigCache?.getConnectionMode() == connectionMode,
                          connectionConfigCache?.getRemoteServerIp() == rawServerIp,
                          connectionConfigCache?.isEmbeddedTailscaleTransport() == true else {
                        return false
                    }
                    let endpointChanged = serverIp != remoteServerIp
                    remoteEndpointPreservationDiagnostics = RemoteEndpointPreservationDiagnostics(
                        retainedTunnelCheckPerformed: false,
                        hasMatchingCachedTunnel: false,
                        preserveEndpoint: serverIp != nil,
                        reason: "embedded Tailscale uses a stable configured endpoint; readiness owns the single live probe"
                    )
                    guard lastConnectionMode != connectionMode || endpointChanged else {
                        return false
                    }
                    remoteServerIp = serverIp
                    isRemoteServerIpReachable = false
                    connectionConfigCache?.setRemoteReachable(false)
                    connectionConfigCache?.setTunnelIfaceIp(nil)
                    connectionConfigCache?.setTunnelIfaceSubnetMask(nil)
                    connectionConfigCache?.setTunnelPeerIp(nil)
                    connectionConfigCache?.setTunnelPeerSubnetMask(nil)
                    connectionConfigCache?.setTunnelPeerReachable(false)
                    connectionConfigCache?.setOverrideTunnelPeerReachable(false)
                    reportedPeerIp = nil
                    debugLog("[minimuxer] [iface] embedded Tailscale endpoint retained without a speculative TCP probe")
                    return true
                }

                let canRetainExistingTunnel = CellularHandoffPolicy.canRetainExistingTunnel(
                    isEmbeddedTailscaleTransport: embeddedTailscaleTransport,
                    connectionMode: connectionMode,
                    pairingType: gateway.pairingFileType
                )

                // Probe the TCP endpoint, then inspect an existing tunnel before
                // service-port discovery can mutate the gateway generation.
                var reachable = await tcpProbe(serverIp, resolveServicePort: false)
                guard refreshID == latestRefreshID,
                      refreshGeneration == connectionConfigurationGeneration,
                      connectionConfigCache?.getConnectionMode() == connectionMode,
                      connectionConfigCache?.getRemoteServerIp() == rawServerIp,
                      connectionConfigCache?.isEmbeddedTailscaleTransport() != true else {
                    return false
                }
                var retainedTunnelCheckPerformed = false
                var hasMatchingCachedTunnel = false
                if CellularHandoffPolicy.shouldCheckRetainedTunnelBeforePortResolution(
                    tcpProbeSucceeded: reachable,
                    isEmbeddedTailscaleTransport: embeddedTailscaleTransport,
                    connectionMode: connectionMode,
                    pairingType: gateway.pairingFileType
                ), let serverIp {
                    retainedTunnelCheckPerformed = true
                    hasMatchingCachedTunnel = await gateway.hasRetainedRPPairingTunnel(
                        endpointIP: serverIp,
                        remotePairingPort: gateway.servicePort
                    )
                }
                guard refreshID == latestRefreshID,
                      refreshGeneration == connectionConfigurationGeneration,
                      connectionConfigCache?.getConnectionMode() == connectionMode,
                      connectionConfigCache?.getRemoteServerIp() == rawServerIp,
                      connectionConfigCache?.isEmbeddedTailscaleTransport() != true else {
                    return false
                }
                if !reachable,
                   CellularHandoffPolicy.shouldResolveServicePortAfterFailedProbe(
                       isCellularPath: isCellularPath,
                       isEmbeddedTailscaleTransport: embeddedTailscaleTransport,
                       connectionMode: connectionMode,
                       pairingType: gateway.pairingFileType,
                       hasMatchingCachedTunnel: hasMatchingCachedTunnel
                   ) {
                    reachable = await retryTCPProbeAfterServicePortResolution(serverIp)
                    guard refreshID == latestRefreshID,
                      refreshGeneration == connectionConfigurationGeneration,
                          connectionConfigCache?.getConnectionMode() == connectionMode,
                          connectionConfigCache?.getRemoteServerIp() == rawServerIp,
                          connectionConfigCache?.isEmbeddedTailscaleTransport() != true else {
                        return false
                    }
                }

                let endpointUnchanged = serverIp != nil && serverIp == remoteServerIp
                let preserveCachedSession = !reachable && CellularHandoffPolicy.shouldPreserveRemoteEndpoint(
                    isEmbeddedTailscaleTransport: embeddedTailscaleTransport,
                    connectionMode: connectionMode,
                    endpointIP: serverIp ?? "",
                    previousEndpointIP: remoteServerIp,
                    pairingType: gateway.pairingFileType,
                    hasMatchingCachedTunnel: hasMatchingCachedTunnel
                )
                let reason: String
                if reachable {
                    reason = "TCP probe succeeded"
                } else if serverIp == nil {
                    reason = "remote endpoint is missing"
                } else if !canRetainExistingTunnel {
                    reason = "transport/protocol is not eligible for retained-tunnel preservation"
                } else if !hasMatchingCachedTunnel {
                    reason = "no retained tunnel matches the current configuration"
                } else if !endpointUnchanged {
                    reason = "retained tunnel matched, but the configured endpoint changed"
                } else {
                    reason = "matching retained tunnel and unchanged endpoint; live RSD check required"
                }
                let diagnostics = RemoteEndpointPreservationDiagnostics(
                    retainedTunnelCheckPerformed: retainedTunnelCheckPerformed,
                    hasMatchingCachedTunnel: hasMatchingCachedTunnel,
                    preserveEndpoint: preserveCachedSession,
                    reason: reason
                )
                let previousPreserveDecision = remoteEndpointPreservationDiagnostics.preserveEndpoint
                remoteEndpointPreservationDiagnostics = diagnostics

                if self.lastConnectionMode == connectionMode &&
                    serverIp == remoteServerIp &&
                    reachable == isRemoteServerIpReachable &&
                    preserveCachedSession == previousPreserveDecision
                {
                    debugLog("[minimuxer] [iface] no remote server state changes detected, skipping refresh")
                    return false
                }
                remoteServerIp = serverIp
                isRemoteServerIpReachable = reachable
                // set states for this mode
                // NOTE: we do not alter user configured remote server IP
                connectionConfigCache?.setRemoteReachable(reachable)
                // clear auto discovered states but not explicit override!
                connectionConfigCache?.setTunnelIfaceIp(nil)
                connectionConfigCache?.setTunnelIfaceSubnetMask(nil)
                connectionConfigCache?.setTunnelPeerIp(nil)
                connectionConfigCache?.setTunnelPeerSubnetMask(nil)
                connectionConfigCache?.setTunnelPeerReachable(false)
                connectionConfigCache?.setOverrideTunnelPeerReachable(false)
                reportedPeerIp = nil
            
                debugLog("""
                [minimuxer] [iface] refresh
                  • mode: .\(connectionMode)
                  • remote server IP: \(remoteServerIp ?? "nil")
                  • remote server reachable: \(isRemoteServerIpReachable)
                
                """)
                return true
        }
    }

    struct CandidatePeer: Equatable, Sendable {
        let tunnel: TunnelNetInfo
        let ip: String
        let mask: String?
    }

    static func resolveCandidateTunnels(from interfaces: Set<NetInfo>) -> [TunnelNetInfo] {
        interfaces
            .compactMap { $0 as? TunnelNetInfo }
            .filter { 
                $0.tunnelType == .utun && 
                !$0.interfaceAddresses.v4.isEmpty && $0.interfaceAddresses.v6.isEmpty 
            }
            .sorted { $0.name < $1.name }
    }

    static func resolveCandidatePeers(from interfaces: Set<NetInfo>) -> [CandidatePeer] {
        resolveCandidateTunnels(from: interfaces).flatMap { resolveCandidatePeers(for: $0) }
    }

    private func resolveLocalVPNTunnel(from interfaces: Set<NetInfo>) async -> (tunnel: TunnelNetInfo?, candidatePeer: CandidatePeer?, isReachable: Bool) {
        // pick all candidate peer ips
        let candidates = Self.resolveCandidatePeers(from: interfaces)
        guard !candidates.isEmpty else { return (nil, nil, false) }

        // parallelized tcp service port probing on all candidate ips
        let resolved = await withTaskGroup(of: CandidatePeer?.self, returning: CandidatePeer?.self) { group in
            for candidate in candidates {
                group.addTask { await self.tcpProbe(candidate.ip) ? candidate : nil }
            }
            for await case let candidate? in group {
                group.cancelAll()
                return candidate
            }
            return nil
        }

        if let resolved {
            return (resolved.tunnel, resolved, true)
        }

        return (nil, nil, false)
    }

    private static func isValidCandidatePeer(_ ip: String, for tunnel: TunnelNetInfo) -> Bool {
        guard !ip.isEmpty,
               ip != "0.0.0.0",             // reject catch all  addr (not unicast connectable)
               ip != "default",             // reject default    addr (not unicast connectable)
               ip != "255.255.255.255",     // reject broadcast  addr (not unicast connectable)
              !ip.hasPrefix("127."),        // reject localhost  addr (not preferred coz ourself)
              !ip.hasPrefix("224."),        // reject multicast  addr (not unicast connectable)
              !ip.hasPrefix("239.") else    // private multicast addr (not unicast connectable)
        {
            return false
        }
        // Reject self-addresses
        let isSelf = tunnel.interfaceAddresses.v4.contains { $0.host == ip }
        return !isSelf
    }

    private static func resolveCandidatePeers(for tunnel: TunnelNetInfo) -> [CandidatePeer] {
        var candidates: [CandidatePeer] = []
        var seen = Set<String>()

        func addCandidate(_ ip: String?, mask: String?) {
            guard let ip = ip, isValidCandidatePeer(ip, for: tunnel), !seen.contains(ip) else { return }
            seen.insert(ip)
            let candidate = CandidatePeer(tunnel: tunnel, ip: ip, mask: mask)
            candidates.append(candidate)
        }

        // Priority 1: Destination Gateway from route table
        for route in tunnel.destinationRoutes {
            addCandidate(route.gatewayIPv4, mask: "255.255.255.255")
        }
        // Priority 2: Target Destination IP from route table (preserves route destination subnet mask)
        for route in tunnel.destinationRoutes {
            addCandidate(route.destinationIPv4, mask: route.destinationIPv4Mask)
        }
        // Priority 3: Point-to-point link layer destination
        addCandidate(tunnel.linkLayerDestinationIP?.v4?.host, mask: "255.255.255.255")

        return candidates
    }
}
