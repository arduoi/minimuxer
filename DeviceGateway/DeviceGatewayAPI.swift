//
//  DeviceGatewayAPI.swift
//  Minimuxer
//
//  Created by Magesh K on 22/08/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import MinimuxerCommon

public struct PairedDeviceRecord: Sendable {
    public let name: String
    public let model: String
    public let pairingFilePath: String
    public let pairingFile: any PairingFile
    
    public init(name: String, model: String, pairingFilePath: String, pairingFile: any PairingFile) {
        self.name = name
        self.model = model
        self.pairingFilePath = pairingFilePath
        self.pairingFile = pairingFile
    }
}

/// Authenticated loopback SOCKS5 endpoint used by an injected app-scoped transport.
public struct Socks5ProxyConfiguration: Sendable, Equatable {
    public let address: String
    public let port: UInt16
    public let username: String
    public let password: String

    public init(address: String, port: UInt16, username: String, password: String) {
        self.address = address
        self.port = port
        self.username = username
        self.password = password
    }
}

/// One atomic snapshot of the connection inputs used by an FFI operation.
package struct GatewayConnectionConfigurationSnapshot: Sendable, Equatable {
    package let endpointIP: String?
    package let port: UInt16
    package let socks5ProxyConfiguration: Socks5ProxyConfiguration?
    package let generation: UInt64

    package init(
        endpointIP: String?,
        port: UInt16,
        socks5ProxyConfiguration: Socks5ProxyConfiguration?,
        generation: UInt64
    ) {
        self.endpointIP = endpointIP
        self.port = port
        self.socks5ProxyConfiguration = socks5ProxyConfiguration
        self.generation = generation
    }
}

/// Outcome of an endpoint probe. A refused endpoint is distinct from a dead
/// local SOCKS5 proxy, authentication failure, timeout, or transient transport error.
public enum DeviceConnectionProbeResult: Sendable, Equatable {
    case reachable
    case endpointUnreachable
    case proxyUnavailable
    case proxyAuthenticationFailed
    case timedOut
    case transportFailure
    case invalidConfiguration

    public var isReachable: Bool {
        self == .reachable
    }
}

/// Result of a fresh RSD request made only through the already-cached
/// Remote Pairing CDTunnel. `stale` denotes a definitively closed adapter or
/// invalid RSD response whose handles were released; transient failures retain it.
public enum RetainedRPPairingTunnelProbeResult: Sendable, Equatable {
    case notAvailable
    case alive
    case stale
    case transientFailure
}

public protocol DeviceGatewayAPI: AnyObject, Sendable {
    var requiresUsbmuxd: Bool { get }
    var pairingFileType: PairingProtocol { get }
    var pairingFileData: Data? { get }
    var pairingDataDict: [String: any Sendable]? { get }

    func getPort(for protocolType: PairingProtocol) -> UInt16
    func setPort(_ port: UInt16, for protocolType: PairingProtocol)

    func start(pairingFileContent: String, preferred: PairingProtocol?) async throws
    func stop() async throws
    func setDeviceEndpointIp(_ ip: String?)
    func setSocks5Proxy(_ configuration: Socks5ProxyConfiguration?)
    func testDeviceConnection(ip: String, port: UInt16, timeoutMs: Int) -> Bool
    func probeDeviceConnection(ip: String, port: UInt16, timeoutMs: Int) -> DeviceConnectionProbeResult
    func hasRetainedRPPairingTunnel(endpointIP: String, remotePairingPort: UInt16) async -> Bool
    func probeRetainedRPPairingTunnel(endpointIP: String, remotePairingPort: UInt16) async -> RetainedRPPairingTunnelProbeResult
    func setLogging(_ enabled: Bool)

    func fetchUDID() async throws -> String
    func getLockdownValue(key: String) async throws -> String

    func isDDIMounted() async throws -> Bool
    func mountDeveloperImage(image: Data, signature: Data) async throws
    func mountPersonalizedDdi(image: Data, trustcache: Data, manifest: Data) async throws

    func installProvisioningProfile(profile: Data) async throws
    func removeProvisioningProfile(id: String) async throws
    func dumpProfiles(docsPath: String) async throws -> String
    func removeApp(bundleId: String) async throws
    func sendIpaAfc(bundleId: String, ipaBytes: Data) async throws
    func sendAppBundleAfc(bundleId: String, appURL: URL) async throws
    func installIpa(bundleId: String) async throws
    func installAppBundle(bundleId: String, appName: String) async throws
    func wipeContainer(identifier: String) async throws

    func debugApp(appId: String) async throws
    func debugProcess(pid: UInt32) async throws

    func performHeartbeat(interval: UInt64) async throws -> UInt64

    func startWirelessPair(
        hostName: String,
        hostModel: String,
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)?,
        onReady: @escaping @Sendable (String, UInt16, [String: String]) -> Void,
        onPin: @escaping @Sendable (String) -> Void
    ) async throws -> PairedDeviceRecord

    func triggerWirelessPair(
        targetIp: String,
        targetPort: UInt16,
        hostName: String,
        hostModel: String,
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)?,
        onRequestPin: @escaping @Sendable (@escaping @Sendable (String?) -> Void) -> Void
    ) async throws -> PairedDeviceRecord

    func afcListDirectory(bundleId: String, path: String) async throws -> [String]
    func afcReadFile(bundleId: String, path: String) async throws -> Data
    func afcGetFileInfo(bundleId: String, path: String) async throws -> (isDirectory: Bool, fileSize: Int64)
}

public extension DeviceGatewayAPI {
    func start(pairingFileContent: String, preferred: PairingProtocol? = nil) async throws {
        try await start(pairingFileContent: pairingFileContent, preferred: preferred)
    }

    // Active service port for the currently loaded pairing file mode
    var servicePort: UInt16 {
        getPort(for: pairingFileType)
    }

    /// Default gateways expose endpoint reachability as a Boolean. Backends
    /// with a separate proxy path can return the more precise transport result.
    func probeDeviceConnection(ip: String, port: UInt16, timeoutMs: Int) -> DeviceConnectionProbeResult {
        testDeviceConnection(ip: ip, port: port, timeoutMs: timeoutMs)
            ? .reachable
            : .endpointUnreachable
    }

    /// Gate cellular handoff to gateways which can prove the exact cached
    /// Remote Pairing session; other backends retain their existing behaviour.
    func hasRetainedRPPairingTunnel(endpointIP: String, remotePairingPort: UInt16) async -> Bool {
        false
    }

    /// The default backend has no retained Remote Pairing tunnel to probe.
    func probeRetainedRPPairingTunnel(endpointIP: String, remotePairingPort: UInt16) async -> RetainedRPPairingTunnelProbeResult {
        .notAvailable
    }
}
