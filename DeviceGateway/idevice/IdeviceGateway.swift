//
//  IdeviceGateway.swift
//  SideStore
//
//  Created by Magesh K on 05/07/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import IDevice
import DeviceGatewayAPI
import GatewayFFIDispatcher
import MinimuxerCommon

internal final class IdeviceGatewayError: DeviceGatewayError, @unchecked Sendable {
    override var errorDescription: String? {
        switch code {
        case .connectionFailed:
            return "Failed to connect to device: \(reason)"
        default:
            return super.errorDescription
        }
    }
}



extension String {
    // Un-escapes literal "\\n" and "\\\"" escape sequences into real line breaks and quotes.
    var cleanedErrorFormatting: String {
        return self
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")
    }
}

private struct RetainedRSDProbeRetryToken: Equatable, Sendable {
    let sessionID: UInt64
    let identity: GatewayTunnelIdentity
    let configuration: GatewayConnectionConfigurationSnapshot
}

private struct PendingRetainedRSDProbeRetry: Sendable {
    let token: RetainedRSDProbeRetryToken
    var budget: RetainedTunnelProbeRetryBudget
    var retryInFlight = false
}

private enum RetainedRSDProbeAttempt: Sendable {
    case finished(RetainedRPPairingTunnelProbeResult)
    case retry(RetainedRSDProbeRetryToken)
}

private enum RetainedRSDProbeError: Error {
    case transientTransport(code: Int32, message: String)
    case closedAdapter(String)
    case invalidResponse(String)
}

public final class IdeviceGateway: BaseDeviceGateway, DeviceGatewayAPI, @unchecked Sendable {
    public static let shared = IdeviceGateway()
    public let requiresUsbmuxd: Bool = false
    var lastError: Error? = nil

    private func getRustPlistString(_ node: plist_t) -> String? {
        var valPtr: UnsafeMutablePointer<Int8>? = nil
        plist_get_string_val(node, &valPtr)
        if let ptr = valPtr {
            let val = String(cString: ptr)
            free(ptr)
            return val
        }
        return nil
    }

    private func getErrorMessage(from err: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        if let msgPtr = err.pointee.message {
            return String(cString: msgPtr).cleanedErrorFormatting
        }
        return "Error code \(err.pointee.code)"
    }

    private func safeFreeError(_ err: UnsafeMutablePointer<IdeviceFfiError>?) {
        guard let err = err else { return }
        let addr = Int(bitPattern: err)
        if addr > 0xff {
            idevice_error_free(err)
        }
    }

    private func safeFreePlist(_ plist: plist_t?) {
        guard let plist = plist else { return }
        let addr = Int(bitPattern: plist)
        if addr > 0xff {
            plist_free(plist)
        }
    }

    private var pairingFile: OpaquePointer? = nil
    private var adapter: OpaquePointer? = nil
    private var handshake: OpaquePointer? = nil
    private let ffiDispatcher = GatewayFFIDispatcher(label: "org.sidestore.IdeviceGateway.FFI")
    private var pairingConfigurationGeneration: UInt64 = 0
    private var cachedTunnelIdentity: GatewayTunnelIdentity?
    private var nextTunnelSessionID: UInt64 = 0
    private var activeTunnelSessionID: UInt64?
    private var cellularHandoffSessionID: UInt64?
    private var pendingRetainedRSDProbeRetry: PendingRetainedRSDProbeRetry?

    public override init() {
        try! super.init()
    }

    deinit {
        // Every queued FFI operation retains self until it returns, so no request
        // can still be using these handles when deinitialisation begins.
        releaseConnectionHandles()
        releasePairingFile()
    }

    public override func cleanup() {
        ffiDispatcher.enqueue { [weak self] in
            self?.cleanupOnFFIQueue()
        }
    }

    private func cleanupOnFFIQueue() {
        debugLog("[IdeviceGateway] cleanup() called")
        pairingConfigurationGeneration &+= 1
        releaseConnectionHandles()
        releasePairingFile()
        lastError = nil
        super.setInitialized(false)
        super.setPairingFileData(nil)
        super.setPairingFileType(.unknown)
    }

    private func releasePairingFile() {
        guard let pairingFile else { return }
        self.pairingFile = nil
        verboseLog("[IdeviceGateway] cleanup() freeing pairingFile")
        if pairingFileType == .rppairing {
            rp_pairing_file_free(pairingFile)
        } else {
            idevice_pairing_file_free(pairingFile)
        }
    }

    private func releaseConnectionHandles() {
        let oldHandshake = handshake
        handshake = nil
        let oldAdapter = adapter
        adapter = nil
        cachedTunnelIdentity = nil
        activeTunnelSessionID = nil
        cellularHandoffSessionID = nil
        pendingRetainedRSDProbeRetry = nil

        if let oldHandshake {
            rsd_handshake_free(oldHandshake)
        }
        if let oldAdapter {
            adapter_free(oldAdapter)
        }
    }

    private func verifyInitialized() throws {
        guard isInitialized else {
            debugLog("[IdeviceGateway] verifyInitialized() failed: Gateway has not been initialized.")
            throw IdeviceGatewayError(.notInitialized)
        }
    }

    public override func invalidateConnection() {
        debugLog("[IdeviceGateway] invalidateConnection() requested")
        enqueueConnectionInvalidation(after: nil)
    }

    public override func invalidateConnection(forConnectionConfigurationGeneration generation: UInt64) {
        debugLog("[IdeviceGateway] invalidateConnection() requested for generation \(generation)")
        enqueueConnectionInvalidation(after: generation)
    }

    private func enqueueConnectionInvalidation(after generation: UInt64?) {
        ffiDispatcher.enqueue { [weak self] in
            guard let self else { return }
            if let generation,
               let cachedTunnelIdentity = self.cachedTunnelIdentity,
               cachedTunnelIdentity.connectionConfigurationGeneration >= generation {
                debugLog("[IdeviceGateway] skipped obsolete connection invalidation")
                return
            }
            self.releaseConnectionHandles()
        }
    }

    private func requireCurrentConnectionConfiguration(
        _ configuration: GatewayConnectionConfigurationSnapshot
    ) throws {
        guard isCurrentConnectionConfiguration(configuration) else {
            throw IdeviceGatewayError(.connectionFailed, reason: "Connection configuration changed during the operation")
        }
    }

    private func cachedTunnelIdentityMatches(
        configuration: GatewayConnectionConfigurationSnapshot
    ) -> Bool {
        guard pairingFileType == .rppairing,
              let cachedTunnelIdentity,
              let endpointIP = configuration.endpointIP,
              activeTunnelSessionID != nil,
              adapter != nil,
              handshake != nil else {
            return false
        }
        return cachedTunnelIdentity == GatewayTunnelIdentity(
            endpointIP: endpointIP,
            remotePairingPort: configuration.port,
            connectionConfigurationGeneration: configuration.generation,
            pairingConfigurationGeneration: pairingConfigurationGeneration
        )
    }

    private func syncHasRetainedRPPairingTunnel(
        endpointIP: String,
        remotePairingPort: UInt16,
        configuration: GatewayConnectionConfigurationSnapshot
    ) -> Bool {
        guard configuration.endpointIP == endpointIP,
              configuration.port == remotePairingPort,
              isCurrentConnectionConfiguration(configuration) else {
            return false
        }
        return cachedTunnelIdentityMatches(configuration: configuration)
    }

    /// Performs a fresh Lockdown/RSD request directly over the cached adapter.
    /// This deliberately does not call `ensureRPConnection()` or retry with a
    /// new Remote Pairing/TLS-PSK session.
    private func syncGetLockdownValueOnCurrentTunnel(
        key: String,
        configuration: GatewayConnectionConfigurationSnapshot
    ) throws -> String {
        try verifyInitialized()
        try requireCurrentConnectionConfiguration(configuration)
        guard pairingFileType == .rppairing,
              let adapter,
              let handshake else {
            throw IdeviceGatewayError(.noConnection, reason: "No cached Remote Pairing tunnel")
        }

        var client: OpaquePointer?
        if let error = lockdownd_connect_rsd(adapter, handshake, &client) {
            let code = error.pointee.code
            let message = getErrorMessage(from: error)
            safeFreeError(error)
            if RetainedRSDProbeRetryPolicy.isDefinitivelyClosedAdapter(message: message) {
                throw RetainedRSDProbeError.closedAdapter(message)
            }
            if RetainedRSDProbeRetryPolicy.isTransientTransportError(code: code, message: message) {
                throw RetainedRSDProbeError.transientTransport(code: code, message: message)
            }
            throw RetainedRSDProbeError.invalidResponse(
                "Cached RSD service connect failed (code \(code)): \(message)"
            )
        }
        guard let client else {
            throw RetainedRSDProbeError.transientTransport(
                code: 1,
                message: "Cached RSD service client was nil"
            )
        }
        defer { lockdownd_client_free(client) }

        var value: plist_t?
        if let error = lockdownd_get_value(client, key, nil, &value) {
            let code = error.pointee.code
            let message = getErrorMessage(from: error)
            safeFreeError(error)
            if RetainedRSDProbeRetryPolicy.isDefinitivelyClosedAdapter(message: message) {
                throw RetainedRSDProbeError.closedAdapter(message)
            }
            if RetainedRSDProbeRetryPolicy.isTransientTransportError(code: code, message: message) {
                throw RetainedRSDProbeError.transientTransport(code: code, message: message)
            }
            throw RetainedRSDProbeError.invalidResponse(
                "Cached RSD request failed (code \(code)): \(message)"
            )
        }
        guard let value else {
            throw RetainedRSDProbeError.invalidResponse("Cached RSD request returned no value")
        }
        defer { safeFreePlist(value) }
        try requireCurrentConnectionConfiguration(configuration)
        guard let result = getRustPlistString(value) else {
            throw RetainedRSDProbeError.invalidResponse("Cached RSD value was not a string")
        }
        return result
    }

    private func retainedProbeTokenMatches(_ token: RetainedRSDProbeRetryToken) -> Bool {
        guard activeTunnelSessionID == token.sessionID,
              cachedTunnelIdentity == token.identity,
              isCurrentConnectionConfiguration(token.configuration),
              cachedTunnelIdentityMatches(configuration: token.configuration),
              let endpointIP = token.configuration.endpointIP else {
            return false
        }
        return syncHasRetainedRPPairingTunnel(
            endpointIP: endpointIP,
            remotePairingPort: token.configuration.port,
            configuration: token.configuration
        )
    }

    private func syncProbeRetainedRPPairingTunnel(
        endpointIP: String,
        remotePairingPort: UInt16,
        configuration: GatewayConnectionConfigurationSnapshot
    ) -> RetainedRSDProbeAttempt {
        // A separate async call owns the one delayed recheck. Do not start a
        // second RSD operation while that same session is waiting for the path.
        guard pendingRetainedRSDProbeRetry == nil else {
            return .finished(.notAvailable)
        }
        guard syncHasRetainedRPPairingTunnel(
            endpointIP: endpointIP,
            remotePairingPort: remotePairingPort,
            configuration: configuration
        ),
              let sessionID = activeTunnelSessionID,
              let identity = cachedTunnelIdentity else {
            return .finished(.notAvailable)
        }
        let token = RetainedRSDProbeRetryToken(
            sessionID: sessionID,
            identity: identity,
            configuration: configuration
        )

        do {
            let uniqueDeviceID = try syncGetLockdownValueOnCurrentTunnel(
                key: "UniqueDeviceID",
                configuration: configuration
            )
            guard !uniqueDeviceID.isEmpty else {
                throw RetainedRSDProbeError.invalidResponse("Cached RSD returned an empty device identity")
            }
            guard retainedProbeTokenMatches(token) else {
                debugLog("[IdeviceGateway] retained RSD probe discarded after connection configuration changed")
                return .finished(.notAvailable)
            }
            cellularHandoffSessionID = sessionID
            debugLog("[IdeviceGateway] fresh RSD probe succeeded through retained CDTunnel (session=\(sessionID))")
            return .finished(.alive)
        } catch let error as RetainedRSDProbeError {
            guard retainedProbeTokenMatches(token) else {
                return .finished(.notAvailable)
            }
            switch error {
            case .transientTransport(let code, let message):
                pendingRetainedRSDProbeRetry = PendingRetainedRSDProbeRetry(
                    token: token,
                    budget: RetainedTunnelProbeRetryBudget(sessionID: sessionID, identity: identity)
                )
                let settleDelaySeconds = RetainedRSDProbeRetryPolicy.pathSettleDelayNanoseconds / 1_000_000_000
                debugLog("[IdeviceGateway] retained RSD probe timed out or lost transport (code \(code): \(message)); retaining session \(sessionID) for one recheck after \(settleDelaySeconds)s path settling")
                return .retry(token)
            case .closedAdapter(let message):
                debugLog("[IdeviceGateway] retained RSD probe found a definitively closed adapter (session=\(sessionID)): \(message); releasing stale handles without a path-settle retry")
                releaseConnectionHandles()
                return .finished(.stale)
            case .invalidResponse(let message):
                debugLog("[IdeviceGateway] retained RSD probe returned an invalid response (session=\(sessionID)): \(message); releasing stale handles")
                releaseConnectionHandles()
                return .finished(.stale)
            }
        } catch {
            guard retainedProbeTokenMatches(token) else {
                return .finished(.notAvailable)
            }
            debugLog("[IdeviceGateway] retained RSD probe failed through session \(sessionID) (\(error.localizedDescription)); releasing stale handles")
            releaseConnectionHandles()
            return .finished(.stale)
        }
    }

    private func syncRetryRetainedRPPairingTunnel(
        _ token: RetainedRSDProbeRetryToken
    ) -> RetainedRPPairingTunnelProbeResult {
        guard var pending = pendingRetainedRSDProbeRetry,
              pending.token == token,
              !pending.retryInFlight,
              retainedProbeTokenMatches(token),
              pending.budget.consumeRetry(sessionID: token.sessionID, identity: token.identity) else {
            return .notAvailable
        }
        pending.retryInFlight = true
        pendingRetainedRSDProbeRetry = pending

        do {
            let uniqueDeviceID = try syncGetLockdownValueOnCurrentTunnel(
                key: "UniqueDeviceID",
                configuration: token.configuration
            )
            guard !uniqueDeviceID.isEmpty else {
                throw RetainedRSDProbeError.invalidResponse("Cached RSD returned an empty device identity")
            }
            guard retainedProbeTokenMatches(token) else {
                pendingRetainedRSDProbeRetry = nil
                return .notAvailable
            }
            cellularHandoffSessionID = token.sessionID
            pendingRetainedRSDProbeRetry = nil
            debugLog("[IdeviceGateway] bounded retained RSD recheck succeeded through CDTunnel (session=\(token.sessionID))")
            return .alive
        } catch let error as RetainedRSDProbeError {
            guard retainedProbeTokenMatches(token) else {
                pendingRetainedRSDProbeRetry = nil
                return .notAvailable
            }
            switch error {
            case .closedAdapter(let message):
                debugLog("[IdeviceGateway] bounded retained RSD recheck found a definitively closed adapter through session \(token.sessionID) (\(message)); releasing stale handles")
            case .transientTransport(let code, let message):
                debugLog("[IdeviceGateway] bounded retained RSD recheck still failed transiently through session \(token.sessionID) (code \(code): \(message)); releasing stale handles after the single retry")
            case .invalidResponse(let message):
                debugLog("[IdeviceGateway] bounded retained RSD recheck returned an invalid response through session \(token.sessionID) (\(message)); releasing stale handles")
            }
            releaseConnectionHandles()
            return .stale
        } catch {
            guard retainedProbeTokenMatches(token) else {
                pendingRetainedRSDProbeRetry = nil
                return .notAvailable
            }
            debugLog("[IdeviceGateway] bounded retained RSD recheck failed through session \(token.sessionID) (\(error.localizedDescription)); releasing stale handles")
            releaseConnectionHandles()
            return .stale
        }
    }

    private func cancelRetainedRSDProbeRetry(_ token: RetainedRSDProbeRetryToken) {
        guard pendingRetainedRSDProbeRetry?.token == token,
              pendingRetainedRSDProbeRetry?.retryInFlight == false else {
            return
        }
        pendingRetainedRSDProbeRetry = nil
    }

    public func hasRetainedRPPairingTunnel(endpointIP: String, remotePairingPort: UInt16) async -> Bool {
        do {
            return try await ffiDispatcher.perform {
                let configuration = self.connectionConfigurationSnapshot(for: .rppairing)
                return self.syncHasRetainedRPPairingTunnel(
                    endpointIP: endpointIP,
                    remotePairingPort: remotePairingPort,
                    configuration: configuration
                )
            }
        } catch {
            return false
        }
    }

    public func probeRetainedRPPairingTunnel(
        endpointIP: String,
        remotePairingPort: UInt16
    ) async -> RetainedRPPairingTunnelProbeResult {
        let configuration = connectionConfigurationSnapshot(for: .rppairing)
        let attempt: RetainedRSDProbeAttempt
        do {
            attempt = try await ffiDispatcher.perform {
                return self.syncProbeRetainedRPPairingTunnel(
                    endpointIP: endpointIP,
                    remotePairingPort: remotePairingPort,
                    configuration: configuration
                )
            }
        } catch {
            debugLog("[IdeviceGateway] retained RSD probe could not be dispatched")
            return .notAvailable
        }

        guard case .retry(let token) = attempt else {
            if case .finished(let result) = attempt { return result }
            return .notAvailable
        }

        do {
            try await Task.sleep(nanoseconds: RetainedRSDProbeRetryPolicy.pathSettleDelayNanoseconds)
        } catch {
            _ = try? await ffiDispatcher.perform {
                self.cancelRetainedRSDProbeRetry(token)
            }
            return .notAvailable
        }

        do {
            return try await ffiDispatcher.perform {
                self.syncRetryRetainedRPPairingTunnel(token)
            }
        } catch {
            _ = try? await ffiDispatcher.perform {
                self.cancelRetainedRSDProbeRetry(token)
            }
            debugLog("[IdeviceGateway] bounded retained RSD recheck could not be dispatched")
            return .notAvailable
        }
    }

    public override func stop() async throws {
        // Base stop only calls cleanup(); keep that cleanup on the same queue as
        // every operation that may be using the Rust handles.
        try await ffiDispatcher.perform {
            self.cleanupOnFFIQueue()
        }
    }

    public override func setLogging(_ enabled: Bool) {
        let lowerBoundLevel = IdeviceLogLevel(rawValue: 0)
        #if DEBUG
        let upperBoundLevel = IdeviceLogLevel(rawValue: 5)
        #else
        let upperBoundLevel = IdeviceLogLevel(rawValue: enabled ? 1 : 0)
        #endif
        // set actual logging
        idevice_init_logger(upperBoundLevel, lowerBoundLevel, nil)
        super.setLogging(enabled)
    }

    private func syncStart(pairingFileContent: String, preferred: PairingProtocol?) throws {
        debugLog("[IdeviceGateway] start() called, pairingFileContent length: \(pairingFileContent.count)")
        cleanupOnFFIQueue()
        
        #if DEBUG
        setLogging(true)
        #endif

        let parsedPairingFile: any PairingFile
        do {
            parsedPairingFile = try PairingFileParser.parse(content: pairingFileContent, preferred: preferred)
            setPairingFileData(parsedPairingFile.rawData)
            setPairingFileType(parsedPairingFile.mode)
        } catch {
            debugLog("[IdeviceGateway] start() failed: \(error.localizedDescription)")
            throw error
        }

        let data = parsedPairingFile.rawData

        if pairingFileType == .rppairing {
            try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                if let baseAddress = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    verboseLog("[IdeviceGateway] start() calling rp_pairing_file_from_bytes")
                    let err = rp_pairing_file_from_bytes(baseAddress, UInt(data.count), &pairingFile)
                    if err != nil {
                        debugLog("[IdeviceGateway] start() rp_pairing_file_from_bytes failed")
                        throw IdeviceGatewayError(.invalidPairingFile, reason: "rp_pairing_file_from_bytes failed")
                    }
                }
            }
        } else {
            // Traditional usbmuxd / lockdown connection path
            // For pre-iOS 17 devices, a default connection can be established without RPPairing tunnel
            verboseLog("[IdeviceGateway] start() mode = .lockdown")

            // Parse pairing file content XML plist to self.pairingFile IdevicePairingFile*
            try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                if let baseAddress = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    verboseLog("[IdeviceGateway] start() loading lockdown pairing file bytes")
                    let err = idevice_pairing_file_from_bytes(baseAddress, UInt(data.count), &pairingFile)
                    if err != nil {
                        debugLog("[IdeviceGateway] start() idevice_pairing_file_from_bytes failed")
                        throw IdeviceGatewayError(.invalidPairingFile, reason: "idevice_pairing_file_from_bytes failed")
                    }
                    verboseLog("[IdeviceGateway] start() loaded lockdown pairingFile successfully")
                }
            }
        }
        isInitialized = true
    }

    private func withSockaddr<R>(ip: String, port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> R) throws -> R {
        if ip.contains(":") {
            var addr6 = sockaddr_in6()
            addr6.sin6_len = __uint8_t(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            
            var cleanIp = ip
            if let scopeRange = cleanIp.range(of: "%") {
                let ifaceName = String(cleanIp[scopeRange.upperBound...])
                cleanIp = String(cleanIp[..<scopeRange.lowerBound])
                addr6.sin6_scope_id = if_nametoindex(ifaceName)
            } else if cleanIp.lowercased().hasPrefix("fe80:") {
                let en0Idx = if_nametoindex("en0")
                if en0Idx != 0 {
                    addr6.sin6_scope_id = en0Idx
                } else {
                    let awdl0Idx = if_nametoindex("awdl0")
                    addr6.sin6_scope_id = awdl0Idx != 0 ? awdl0Idx : if_nametoindex("lo0")
                }
            }
            
            guard inet_pton(AF_INET6, cleanIp, &addr6.sin6_addr) == 1 else {
                throw IdeviceGatewayError(.invalidTargetEndpoint, reason: "Invalid IPv6 address: \(ip)")
            }
            
            return try withUnsafePointer(to: &addr6) { ptr in
                try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    try body(sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = __uint8_t(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            
            guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
                throw IdeviceGatewayError(.invalidTargetEndpoint, reason: "Invalid IPv4 address: \(ip)")
            }
            
            return try withUnsafePointer(to: &addr) { ptr in
                try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    try body(sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    public override func testDeviceConnection(ip: String, port: UInt16, timeoutMs: Int) -> Bool {
        let configuration = connectionConfigurationSnapshot(for: .rppairing)
        guard let proxy = configuration.socks5ProxyConfiguration else {
            let result = super.testDeviceConnection(ip: ip, port: port, timeoutMs: timeoutMs)
            return isCurrentConnectionConfiguration(configuration) && result
        }
        var error: UnsafeMutablePointer<IdeviceFfiError>?
        do {
            try withSockaddr(ip: ip, port: port) { sockaddrPtr, sockaddrLen in
                proxy.address.withCString { proxyAddress in
                    proxy.username.withCString { proxyUsername in
                        proxy.password.withCString { proxyPassword in
                            error = idevice_tcp_probe_via_socks5(
                                sockaddrPtr,
                                sockaddrLen,
                                proxyAddress,
                                proxy.port,
                                proxyUsername,
                                proxyPassword
                            )
                        }
                    }
                }
            }
        } catch {
            debugLog("[IdeviceGateway] SOCKS5 connectivity probe failed: \(error.localizedDescription)")
            return false
        }
        guard let error else { return isCurrentConnectionConfiguration(configuration) }
        debugLog("[IdeviceGateway] SOCKS5 connectivity probe failed: \(getErrorMessage(from: error))")
        safeFreeError(error)
        return false
    }

    private func freeUnpublishedConnectionHandles(
        adapter: OpaquePointer?,
        handshake: OpaquePointer?
    ) {
        if let handshake {
            rsd_handshake_free(handshake)
        }
        if let adapter {
            adapter_free(adapter)
        }
    }

    private func ensureRPConnection(
        configuration: GatewayConnectionConfigurationSnapshot
    ) throws {
        try requireCurrentConnectionConfiguration(configuration)
        debugLog("[IdeviceGateway] ensureRPConnection() started, adapter: \(String(describing: adapter)), handshake: \(String(describing: handshake))")
        if adapter != nil || handshake != nil {
            if adapter != nil,
               handshake != nil,
               cachedTunnelIdentityMatches(configuration: configuration),
               let activeTunnelSessionID {
                let retained = cellularHandoffSessionID == activeTunnelSessionID
                debugLog("[IdeviceGateway] reusing CDTunnel (session=\(activeTunnelSessionID), retained_after_cellular_handoff=\(retained))")
                return
            }
            debugLog("[IdeviceGateway] cached CDTunnel identity no longer matches; releasing handles before reconnect")
            releaseConnectionHandles()
        }

        guard let pairingFile else {
            debugLog("[IdeviceGateway] ensureRPConnection() failed because pairingFile is nil")
            throw IdeviceGatewayError(.notInitialized, reason: "pairingFile is nil")
        }
        guard let endpointIP = configuration.endpointIP else {
            debugLog("[IdeviceGateway] ensureRPConnection() failed because deviceEndpointIp is nil")
            throw IdeviceGatewayError(.deviceEndpointIpNotAvailable)
        }

        let hostname = MinimuxerConstants.appName
        let rpPort = configuration.port
        let currentPairingGeneration = pairingConfigurationGeneration
        var createdAdapter: OpaquePointer?
        var createdHandshake: OpaquePointer?
        var err: UnsafeMutablePointer<IdeviceFfiError>?

        verboseLog("[IdeviceGateway] ensureRPConnection() connecting to \(endpointIP):\(rpPort), configuration generation \(configuration.generation)")
        debugLog("[IdeviceGateway] establishing new Remote Pairing and TLS-PSK/CDTunnel session")
        do {
            try hostname.withCString { hostPtr in
                try withSockaddr(ip: endpointIP, port: rpPort) { sockaddrPtr, sockaddrLen in
                    if let proxy = configuration.socks5ProxyConfiguration {
                        proxy.address.withCString { proxyAddress in
                            proxy.username.withCString { proxyUsername in
                                proxy.password.withCString { proxyPassword in
                                    err = tunnel_create_rppairing_with_socks5_options(
                                        sockaddrPtr,
                                        sockaddrLen,
                                        hostPtr,
                                        pairingFile,
                                        false,
                                        proxyAddress,
                                        proxy.port,
                                        proxyUsername,
                                        proxyPassword,
                                        nil,
                                        nil,
                                        &createdAdapter,
                                        &createdHandshake
                                    )
                                }
                            }
                        }
                    } else {
                        err = tunnel_create_rppairing_with_options(
                            sockaddrPtr,
                            sockaddrLen,
                            hostPtr,
                            pairingFile,
                            false,
                            nil,
                            nil,
                            &createdAdapter,
                            &createdHandshake
                        )
                    }
                }
            }
        } catch {
            freeUnpublishedConnectionHandles(adapter: createdAdapter, handshake: createdHandshake)
            throw error
        }

        if let err {
            let ffiErr = err.pointee
            let code = ffiErr.code
            let subCode = ffiErr.sub_code
            var msg = ""
            if let msgPtr = ffiErr.message {
                msg = String(cString: msgPtr)
            }
            debugLog("[IdeviceGateway] ensureRPConnection() tunnel_create_rppairing failed with code: \(code), subCode: \(subCode), message: \(msg)")
            defer { idevice_error_free(err) }
            freeUnpublishedConnectionHandles(adapter: createdAdapter, handshake: createdHandshake)
            releaseConnectionHandles()

            if isPairingError(err) {
                let reason = "Handshake failed: \(msg.isEmpty ? "Unknown FFI error" : msg)"
                let error = IdeviceGatewayError(.invalidPairingFile, reason: reason)
                lastError = error
                throw error
            } else {
                let error = IdeviceGatewayError(.connectionFailed, reason: msg.isEmpty ? "Tunnel creation failed" : msg)
                lastError = error
                throw error
            }
        }

        guard let createdAdapter, let createdHandshake else {
            freeUnpublishedConnectionHandles(adapter: createdAdapter, handshake: createdHandshake)
            throw IdeviceGatewayError(.connectionFailed, reason: "Tunnel creation returned incomplete handles")
        }

        let nextSessionID = nextTunnelSessionID &+ 1
        let published = withCurrentConnectionConfiguration(configuration) {
            guard pairingConfigurationGeneration == currentPairingGeneration,
                  pairingFileType == .rppairing else {
                return false
            }
            self.adapter = createdAdapter
            self.handshake = createdHandshake
            self.nextTunnelSessionID = nextSessionID
            self.activeTunnelSessionID = nextSessionID
            self.cachedTunnelIdentity = GatewayTunnelIdentity(
                endpointIP: endpointIP,
                remotePairingPort: rpPort,
                connectionConfigurationGeneration: configuration.generation,
                pairingConfigurationGeneration: currentPairingGeneration
            )
            self.cellularHandoffSessionID = nil
            return true
        }
        guard published == true else {
            freeUnpublishedConnectionHandles(adapter: createdAdapter, handshake: createdHandshake)
            throw IdeviceGatewayError(.connectionFailed, reason: "Connection configuration changed while establishing the tunnel")
        }

        debugLog("[IdeviceGateway] new Remote Pairing and TLS-PSK/CDTunnel handshakes completed (session=\(nextSessionID))")
    }

    private enum PairingErrorCode: Int32 {
        case invalidHostID = 18
        // case pairingDialogResponsePending = 30 // Interactive pairing setup error, not an existing pairing file issue
        // case userDeniedPairing = 31            // Interactive pairing setup error, not an existing pairing file issue
        // case passwordProtected = 32            // Device passcode locked, not an invalid pairing file
        case remotePairing = 103
    }

    private func isPairingError(_ err: UnsafeMutablePointer<IdeviceFfiError>) -> Bool {
        if PairingErrorCode(rawValue: err.pointee.code) != nil {
            return true
        }
        
        if let msgPtr = err.pointee.message {
            let msg = String(cString: msgPtr).lowercased()
            if msg.contains("invalidconf")      || 
               msg.contains("pairing")          || 
               msg.contains("handshake")        ||
               msg.contains("bad_certificate")  || 
               msg.contains("certificate_unknown") 
            {
                return true
            }
        }
        return false
    }

    private func performWithService<T>(
        configuration: GatewayConnectionConfigurationSnapshot,
        connect: @escaping (OpaquePointer?, OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> UnsafeMutablePointer<IdeviceFfiError>?,
        cleanup: @escaping (OpaquePointer?) -> Void,
        serviceName: String,
        action: (OpaquePointer) throws -> T
    ) throws -> T {
        debugLog("[IdeviceGateway] performWithService(\(serviceName)) started")
        try ensureRPConnection(configuration: configuration)
        var client: OpaquePointer? = nil
        var err = connect(adapter, handshake, &client)
        if let firstErr = err {
            let ffiErr = firstErr.pointee
            let code = ffiErr.code
            let subCode = ffiErr.sub_code
            var msg = ""
            if let msgPtr = ffiErr.message {
                msg = String(cString: msgPtr)
            }
            debugLog("[IdeviceGateway] performWithService(\(serviceName)) connect failed with code: \(code), subCode: \(subCode), message: \(msg)")
            idevice_error_free(firstErr)

            // Do not retry an old endpoint/port/proxy snapshot after a setter
            // has advanced the configuration generation.
            try requireCurrentConnectionConfiguration(configuration)
            
            // The failed connect call has returned; replace its stale handles
            // on this queue before retrying with a fresh RSD connection.
            releaseConnectionHandles()
            
            // Retry once with a fresh connection tunnel
            debugLog("[IdeviceGateway] performWithService(\(serviceName)) retrying with fresh connection...")
            do {
                try ensureRPConnection(configuration: configuration)
                err = connect(adapter, handshake, &client)
            } catch let gwErr as IdeviceGatewayError {
                lastError = gwErr
                throw gwErr
            } catch {
                let reason = "Service connection retry failed: \(error.localizedDescription)"
                let errObj = IdeviceGatewayError(.serviceError, reason: reason)
                lastError = errObj
                throw errObj
            }
            
            if let secondErr = err {
                let ffiErr = secondErr.pointee
                let code = ffiErr.code
                let subCode = ffiErr.sub_code
                var retryMsg = ""
                if let msgPtr = ffiErr.message {
                    retryMsg = String(cString: msgPtr)
                }
                debugLog("[IdeviceGateway] performWithService(\(serviceName)) retry connect failed with code: \(code), subCode: \(subCode), message: \(retryMsg)")
                defer { idevice_error_free(secondErr) }
                releaseConnectionHandles()
                
                if isPairingError(secondErr) {
                    let reason = "Service connection failed, error: (\(retryMsg.isEmpty ? "Unknown FFI error" : retryMsg))"
                    let error = IdeviceGatewayError(.invalidPairingFile, reason: reason)
                    lastError = error
                    throw error
                } else {
                    let error = IdeviceGatewayError(.serviceError, reason: "Failed to connect to \(serviceName), error: (\(retryMsg.isEmpty ? "Unknown FFI error" : retryMsg))")
                    lastError = error
                    throw error
                }
            }
        }
        guard let client = client else {
            debugLog("[IdeviceGateway] performWithService(\(serviceName)) client is nil")
            throw IdeviceGatewayError(.serviceError, reason: "Connected client for \(serviceName) was nil")
        }
        defer {
            verboseLog("[IdeviceGateway] performWithService(\(serviceName)) performing cleanup")
            cleanup(client)
        }
        try requireCurrentConnectionConfiguration(configuration)
        verboseLog("[IdeviceGateway] performWithService(\(serviceName)) executing action")
        let result = try action(client)
        try requireCurrentConnectionConfiguration(configuration)
        return result
    }

    private func performWithUsbmuxdService<T>(
        connect: @escaping (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> UnsafeMutablePointer<IdeviceFfiError>?,
        cleanup: @escaping (OpaquePointer?) -> Void,
        serviceName: String,
        action: (OpaquePointer) throws -> T
    ) throws -> T {
        verboseLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) started")
        
        var addr: OpaquePointer? = nil
        var err: UnsafeMutablePointer<IdeviceFfiError>? = nil

        if let envVal = getenv("USBMUXD_SOCKET_ADDRESS") {
            let envAddr = String(cString: envVal)
            verboseLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) using USBMUXD_SOCKET_ADDRESS: \(envAddr)")
            if envAddr.contains(":") {
                let parts = envAddr.split(separator: ":")
                if parts.count == 2, let portVal = UInt16(parts[1]) {
                    let host = String(parts[0])
                    var sockAddr = sockaddr_in()
                    sockAddr.sin_family = sa_family_t(AF_INET)
                    sockAddr.sin_port = portVal.bigEndian
                    sockAddr.sin_addr.s_addr = host.withCString { inet_addr($0) }
                    #if os(macOS) || os(iOS)
                    sockAddr.sin_len = __uint8_t(MemoryLayout<sockaddr_in>.size)
                    #endif
                    
                    err = withUnsafePointer(to: &sockAddr) { ptr in
                        ptr.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { reboundPtr in
                            return idevice_usbmuxd_tcp_addr_new(reboundPtr, socklen_t(MemoryLayout<sockaddr_in>.size), &addr)
                        }
                    }
                } else {
                    debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) invalid USBMUXD_SOCKET_ADDRESS format: \(envAddr)")
                }
            } else {
                #if os(macOS) || os(iOS)
                err = envAddr.withCString { pathPtr in
                    return idevice_usbmuxd_unix_addr_new(pathPtr, &addr)
                }
                #else
                debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) Unix socket not supported on this platform")
                #endif
            }
        }

        if addr == nil {
            err = idevice_usbmuxd_default_addr_new(&addr)
        }

        if let err = err {
            let msg = self.getErrorMessage(from: err)
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) addr creation failed: code=\(err.pointee.code), message=\(msg)")
            defer { idevice_error_free(err) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to get usbmuxd addr: \(msg)")
        }
        guard let addr = addr else {
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) usbmuxd addr is nil")
            throw IdeviceGatewayError(.connectionFailed, reason: "Usbmuxd addr was nil")
        }
        
        var provider: OpaquePointer? = nil
        var provErr: UnsafeMutablePointer<IdeviceFfiError>? = nil
        
        var conn: OpaquePointer? = nil
        let connErr = idevice_usbmuxd_new_default_connection(0, &conn)
        if let connErr = connErr {
            let msg = self.getErrorMessage(from: connErr)
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) new_default_connection failed: code=\(connErr.pointee.code), message=\(msg)")
            defer { idevice_error_free(connErr) }
            idevice_usbmuxd_addr_free(addr)
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to connect to usbmuxd: \(msg)")
        }
        
        if let conn = conn {
            defer { idevice_usbmuxd_connection_free(conn) }
            var devices: UnsafeMutablePointer<OpaquePointer?>? = nil
            var count: Int32 = 0
            let devErr = idevice_usbmuxd_get_devices(conn, &devices, &count)
            if let devErr = devErr {
                let msg = self.getErrorMessage(from: devErr)
                debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) get_devices failed: code=\(devErr.pointee.code), message=\(msg)")
                defer { idevice_error_free(devErr) }
                idevice_usbmuxd_addr_free(addr)
                throw IdeviceGatewayError(.connectionFailed, reason: "Failed to list usbmuxd devices: \(msg)")
            }
            verboseLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) found \(count) devices")
            if count > 0, let devicesPtr = devices, let firstDev = devicesPtr.pointee {
                defer { idevice_usbmuxd_device_list_free(devices, count) }
                let udidPtr = idevice_usbmuxd_device_get_udid(firstDev)
                let deviceID = idevice_usbmuxd_device_get_device_id(firstDev)
                verboseLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) creating provider for deviceID: \(deviceID)")
                provErr = usbmuxd_provider_new(addr, 0, udidPtr, deviceID, MinimuxerConstants.appName, &provider)
                if let udidPtr = udidPtr {
                    idevice_string_free(udidPtr)
                }
            } else {
                verboseLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) no devices found on usbmuxd")
                idevice_usbmuxd_addr_free(addr)
                throw IdeviceGatewayError(.connectionFailed, reason: "No devices found on usbmuxd")
            }
        } else {
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) usbmuxd connection was nil")
            idevice_usbmuxd_addr_free(addr)
            throw IdeviceGatewayError(.connectionFailed, reason: "Usbmuxd connection was nil")
        }
        
        if let provErr = provErr {
            let msg = self.getErrorMessage(from: provErr)
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) provider creation failed: code=\(provErr.pointee.code), message=\(msg)")
            defer { idevice_error_free(provErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to create usbmuxd provider: \(msg)")
        }
        guard let provider = provider else {
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) provider is nil")
            throw IdeviceGatewayError(.connectionFailed, reason: "Usbmuxd provider was nil")
        }
        var providerToFree: OpaquePointer? = provider
        defer {
            if let ptr = providerToFree {
                idevice_provider_free(ptr)
            }
        }

        var client: OpaquePointer? = nil
        let connectErr = connect(provider, &client)
        if let connectErr = connectErr {
            providerToFree = nil
            let msg = self.getErrorMessage(from: connectErr)
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) connect failed: code=\(connectErr.pointee.code), message=\(msg)")
            defer { idevice_error_free(connectErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to connect to \(serviceName), error: (\(msg))")
        }
        guard let client = client else {
            debugLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) client is nil")
            throw IdeviceGatewayError(.serviceError, reason: "Connected client for \(serviceName) was nil")
        }
        defer {
            verboseLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) performing cleanup")
            cleanup(client)
        }
        verboseLog("[IdeviceGateway] performWithUsbmuxdService(\(serviceName)) executing action")
        return try action(client)
    }

    private func performWithTcpService<T>(
        configuration: GatewayConnectionConfigurationSnapshot,
        connect: @escaping (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> UnsafeMutablePointer<IdeviceFfiError>?,
        cleanup: @escaping (OpaquePointer?) -> Void,
        serviceName: String,
        action: (OpaquePointer) throws -> T
    ) throws -> T {
        verboseLog("[IdeviceGateway] performWithTcpService(\(serviceName)) started")
        
        try requireCurrentConnectionConfiguration(configuration)
        guard let deviceEndpointIp = configuration.endpointIP else {
            debugLog("[IdeviceGateway] performWithTcpService(\(serviceName)) failed because deviceEndpointIp is nil")
            throw IdeviceGatewayError(.deviceEndpointIpNotAvailable)
        }
        


        guard let pairingFileData = self.pairingFileData else {
            debugLog("[IdeviceGateway] error: pairingFileData is nil")
            throw IdeviceGatewayError(.connectionFailed, reason: "pairingFileData is nil")
        }

        var tempPairingFile: OpaquePointer? = nil
        let parseErr = pairingFileData.withUnsafeBytes { buf in
            return idevice_pairing_file_from_bytes(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt(pairingFileData.count), &tempPairingFile)
        }
        if let parseErr = parseErr {
            let msg = self.getErrorMessage(from: parseErr)
            debugLog("[IdeviceGateway] error: Failed to parse temporary pairing file: \(msg)")
            defer { safeFreeError(parseErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to parse temporary pairing file: \(msg)")
        }
        guard let tempPairingFile = tempPairingFile else {
            throw IdeviceGatewayError(.connectionFailed, reason: "Temporary pairing file was nil")
        }

        var provider: OpaquePointer? = nil
        let provErr = try withSockaddr(ip: deviceEndpointIp, port: configuration.port) { sockaddrPtr, _ in
            sockaddrPtr.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { reboundPtr in
                return idevice_tcp_provider_new(reboundPtr, tempPairingFile, MinimuxerConstants.appName, &provider)
            }
        }
        if let provErr = provErr {
            let msg = self.getErrorMessage(from: provErr)
            debugLog("[IdeviceGateway] error: Failed to create TCP provider: \(msg)")
            defer { safeFreeError(provErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to create TCP provider: \(msg)")
        }
        guard let provider = provider else {
            debugLog("[IdeviceGateway] error: TCP Provider was nil")
            throw IdeviceGatewayError(.connectionFailed, reason: "TCP Provider was nil")
        }
        var providerToFree: OpaquePointer? = provider
        defer {
            if let ptr = providerToFree {
                idevice_provider_free(ptr)
            }
        }

        var client: OpaquePointer? = nil
        let connectErr = connect(provider, &client)
        if let connectErr = connectErr {
            providerToFree = nil
            let msg = self.getErrorMessage(from: connectErr)
            debugLog("[IdeviceGateway] error: \(serviceName) connect failed: code=\(connectErr.pointee.code), message=\(msg)")
            defer { safeFreeError(connectErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to connect to \(serviceName), error: (\(msg))")
        }
        guard let client = client else {
            throw IdeviceGatewayError(.noConnection)
        }
        defer { cleanup(client) }
        try requireCurrentConnectionConfiguration(configuration)
        let result = try action(client)
        try requireCurrentConnectionConfiguration(configuration)
        return result
    }

    private func performWithEitherService<T>(
        connectRP: @escaping (OpaquePointer?, OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> UnsafeMutablePointer<IdeviceFfiError>?,
        connectLockdown: @escaping (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> UnsafeMutablePointer<IdeviceFfiError>?,
        cleanup: @escaping (OpaquePointer?) -> Void,
        serviceName: String,
        action: (OpaquePointer) throws -> T
    ) throws -> T {
        debugLog("[IdeviceGateway] performWithEitherService(\(serviceName)) started, mode = .\(pairingFileType)")
        let configuration = connectionConfigurationSnapshot(
            for: pairingFileType == .rppairing ? .rppairing : .lockdown
        )
        if pairingFileType == .rppairing {
            return try performWithService(
                configuration: configuration,
                connect: connectRP,
                cleanup: cleanup,
                serviceName: serviceName,
                action: action
            )
        } else {
            return try performWithTcpService(
                configuration: configuration,
                connect: connectLockdown,
                cleanup: cleanup,
                serviceName: serviceName,
                action: action
            )
        }
    }

    private func syncFetchUDID() throws -> String {
        debugLog("[IdeviceGateway] fetchUDID() started, mode = .\(pairingFileType)")
        try verifyInitialized()

        let hwUdid = try syncGetLockdownValue(key: "UniqueDeviceID")
        if !hwUdid.isEmpty {
            verboseLog("[IdeviceGateway] fetchUDID: retrieved live UDID: \(hwUdid)")
            return hwUdid
        }
        debugLog("[IdeviceGateway] fetchUDID: UniqueDeviceID retrieved is empty")
        throw IdeviceGatewayError(.serviceError, reason: "UniqueDeviceID not found on device")
    }

    private func syncGetLockdownValue(key: String) throws -> String {
        debugLog("[IdeviceGateway] getLockdownValue(key: \(key)) started, mode = .\(pairingFileType)")
        try verifyInitialized()

        return try performWithEitherService(
            connectRP: lockdownd_connect_rsd,
            connectLockdown: lockdownd_connect,
            cleanup: lockdownd_client_free,
            serviceName: "lockdownd"
        ) { client in
            if self.pairingFileType == .lockdown, let pairingFileData = self.pairingFileData {
                var pf: OpaquePointer? = nil
                let parseErr = pairingFileData.withUnsafeBytes { buf in
                    idevice_pairing_file_from_bytes(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt(pairingFileData.count), &pf)
                }
                if let parseErr = parseErr {
                    defer { safeFreeError(parseErr) }
                    let msg = self.getErrorMessage(from: parseErr)
                    throw IdeviceGatewayError(.invalidPairingFile, reason: "Failed to parse pairing file: \(msg)")
                }
                if let pf = pf {
                    defer { idevice_pairing_file_free(pf) }
                    verboseLog("[IdeviceGateway] getLockdownValue starting lockdownd session for \(key)")
                    let sessionErr = lockdownd_start_session(client, pf)
                    if let sessionErr = sessionErr {
                        defer { safeFreeError(sessionErr) }
                        let msg = self.getErrorMessage(from: sessionErr)
                        debugLog("[IdeviceGateway] getLockdownValue lockdownd_start_session failed: \(msg)")
                        if self.isPairingError(sessionErr) {
                            throw IdeviceGatewayError(.invalidPairingFile, reason: "Lockdown session failed (pairing invalid): \(msg)")
                        } else {
                            throw IdeviceGatewayError(.connectionFailed, reason: "Lockdown session failed: \(msg)")
                        }
                    }
                }
            }

            var plistVal: plist_t? = nil
            verboseLog("[IdeviceGateway] getLockdownValue calling lockdownd_get_value for \(key)")
            let valErr = lockdownd_get_value(client, key, nil, &plistVal)
            if let valErr = valErr {
                let msg = self.getErrorMessage(from: valErr)
                debugLog("[IdeviceGateway] getLockdownValue lockdownd_get_value failed for \(key): \(msg)")
                defer { safeFreeError(valErr) }
                if self.isPairingError(valErr) {
                    throw IdeviceGatewayError(.invalidPairingFile, reason: "Failed to get lockdown value for key \(key), error: (\(msg))")
                } else {
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to get lockdown value for key \(key), error: (\(msg))")
                }
            }
            guard let plistVal = plistVal else {
                debugLog("[IdeviceGateway] getLockdownValue plistVal is nil for \(key)")
                throw IdeviceGatewayError(.serviceError, reason: "Lockdown value for key '\(key)' is missing")
            }
            defer {
                safeFreePlist(plistVal)
            }
            guard let val = getRustPlistString(plistVal) else {
                debugLog("[IdeviceGateway] getLockdownValue failed to parse plist string for \(key)")
                throw IdeviceGatewayError(.serviceError, reason: "Lockdown value for key '\(key)' could not be decoded as string")
            }
            verboseLog("[IdeviceGateway] getLockdownValue returned: \(val)")
            return val
        }
    }

    private func syncInstallProvisioningProfile(profile: Data) throws {
        debugLog("[IdeviceGateway] installProvisioningProfile() called, profile length: \(profile.count)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: misagent_connect_rsd,
            connectLockdown: misagent_connect,
            cleanup: misagent_client_free,
            serviceName: "misagent"
        ) { client in
            try profile.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                if let baseAddress = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    verboseLog("[IdeviceGateway] installProvisioningProfile() calling misagent_install")
                    let installErr = misagent_install(client, baseAddress, profile.count)
                    if let installErr = installErr {
                        let msg = self.getErrorMessage(from: installErr)
                        debugLog("[IdeviceGateway] installProvisioningProfile() misagent_install failed: \(msg)")
                        defer { safeFreeError(installErr) }
                        throw IdeviceGatewayError(.serviceError, reason: "Failed to install profile, error: (\(msg))")
                    }
                    debugLog("[IdeviceGateway] installProvisioningProfile() misagent_install succeeded")
                }
            }
        }
    }

    private func syncRemoveProvisioningProfile(id: String) throws {
        debugLog("[IdeviceGateway] removeProvisioningProfile() called, id: \(id)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: misagent_connect_rsd,
            connectLockdown: misagent_connect,
            cleanup: misagent_client_free,
            serviceName: "misagent"
        ) { client in
            try id.withCString { idPtr in
                verboseLog("[IdeviceGateway] removeProvisioningProfile() calling misagent_remove")
                let removeErr = misagent_remove(client, idPtr)
                if let removeErr = removeErr {
                    let msg = self.getErrorMessage(from: removeErr)
                    debugLog("[IdeviceGateway] removeProvisioningProfile() misagent_remove failed: \(msg)")
                    defer { safeFreeError(removeErr) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to remove profile, error: (\(msg))")
                }
                debugLog("[IdeviceGateway] removeProvisioningProfile() misagent_remove succeeded")
            }
        }
    }

    private func syncRemoveApp(bundleId: String) throws {
        debugLog("[IdeviceGateway] removeApp() called, bundleId: \(bundleId)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: installation_proxy_connect_rsd,
            connectLockdown: installation_proxy_connect,
            cleanup: installation_proxy_client_free,
            serviceName: "instproxy"
        ) { client in
            try bundleId.withCString { bundleIdPtr in
                verboseLog("[IdeviceGateway] removeApp() calling installation_proxy_uninstall")
                let uninstallErr = installation_proxy_uninstall(client, bundleIdPtr, nil)
                if let uninstallErr = uninstallErr {
                    let msg = self.getErrorMessage(from: uninstallErr)
                    debugLog("[IdeviceGateway] removeApp() installation_proxy_uninstall failed: \(msg)")
                    defer { idevice_error_free(uninstallErr) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to uninstall app, error: (\(msg))")
                }
                debugLog("[IdeviceGateway] removeApp() installation_proxy_uninstall succeeded")
            }
        }
    }

    private func syncsendIpaAfc(bundleId: String, ipaBytes: Data) throws {
        debugLog("[IdeviceGateway] sendIpaAfc() called, bundleId: \(bundleId), ipaBytes size: \(ipaBytes.count)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: afc_client_connect_rsd,
            connectLockdown: afc_client_connect,
            cleanup: afc_client_free,
            serviceName: "AFC client"
        ) { client in
            // Ensure directory
            let stagingDir = MinimuxerConstants.pkgPath
            verboseLog("[IdeviceGateway] sendIpaAfc() creating directory: \(stagingDir)")
            _ = stagingDir.withCString { dirPtr in
                afc_make_directory(client, dirPtr)
            }
            let bundleDir = "\(stagingDir)/\(bundleId)"
            verboseLog("[IdeviceGateway] sendIpaAfc() creating directory: \(bundleDir)")
            _ = bundleDir.withCString { dirPtr in
                afc_make_directory(client, dirPtr)
            }
 
            let path = "\(bundleDir)/app.ipa"
            var fileHandle: OpaquePointer? = nil
            verboseLog("[IdeviceGateway] sendIpaAfc() opening remote file: \(path)")
            let openErr = path.withCString { pathPtr in
                afc_file_open(client, pathPtr, AfcFopenMode(rawValue: 4), &fileHandle) // WrOnly/Wr mode
            }
            if let openErr = openErr {
                let msg = self.getErrorMessage(from: openErr)
                debugLog("[IdeviceGateway] sendIpaAfc() afc_file_open failed: \(msg)")
                defer { idevice_error_free(openErr) }
                throw IdeviceGatewayError(.serviceError, reason: "Failed to open remote AFC file, error: (\(msg))")
            }
            defer {
                verboseLog("[IdeviceGateway] sendIpaAfc() closing remote file handle")
                afc_file_close(fileHandle)
            }
 
            try ipaBytes.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                if let baseAddress = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    verboseLog("[IdeviceGateway] sendIpaAfc() writing data to AFC file")
                    let writeErr = afc_file_write(fileHandle, baseAddress, ipaBytes.count)
                    if let writeErr = writeErr {
                        let msg = self.getErrorMessage(from: writeErr)
                        debugLog("[IdeviceGateway] sendIpaAfc() afc_file_write failed: \(msg)")
                        defer { idevice_error_free(writeErr) }
                        throw IdeviceGatewayError(.serviceError, reason: "Failed to write to AFC file, error: (\(msg))")
                    }
                    debugLog("[IdeviceGateway] sendIpaAfc() afc_file_write succeeded")
                }
            }
        }
    }

    private func syncInstallIpa(bundleId: String) throws {
        debugLog("[IdeviceGateway] installIpa() called, bundleId: \(bundleId)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: installation_proxy_connect_rsd,
            connectLockdown: installation_proxy_connect,
            cleanup: installation_proxy_client_free,
            serviceName: "instproxy"
        ) { client in
            let path = "PublicStaging/\(bundleId)/app.ipa"
            try path.withCString { pathPtr in
                verboseLog("[IdeviceGateway] installIpa() calling installation_proxy_install for path: \(path)")
                let installErr = installation_proxy_install(client, pathPtr, nil)
                if let installErr = installErr {
                    let msg = self.getErrorMessage(from: installErr)
                    debugLog("[IdeviceGateway] installIpa() installation_proxy_install failed: \(msg)")
                    defer { idevice_error_free(installErr) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to install IPA, error: (\(msg))")
                }
                debugLog("[IdeviceGateway] installIpa() installation_proxy_install succeeded")
            }
        }
    }

    private func syncsendAppBundleAfc(bundleId: String, appURL: URL) throws {
        debugLog("[IdeviceGateway] sendAppBundleAfc() called, bundleId: \(bundleId), appURL: \(appURL.path)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: afc_client_connect_rsd,
            connectLockdown: afc_client_connect,
            cleanup: afc_client_free,
            serviceName: "AFC client"
        ) { client in
            let stagingDir = MinimuxerConstants.pkgPath
            verboseLog("[IdeviceGateway] sendAppBundleAfc() creating directory: \(stagingDir)")
            _ = stagingDir.withCString { dirPtr in
                afc_make_directory(client, dirPtr)
            }
            let bundleDir = "\(stagingDir)/\(bundleId)"
            verboseLog("[IdeviceGateway] sendAppBundleAfc() creating directory: \(bundleDir)")
            _ = bundleDir.withCString { dirPtr in
                afc_make_directory(client, dirPtr)
            }
            let remoteAppPath = "\(bundleDir)/\(appURL.lastPathComponent)"
            verboseLog("[IdeviceGateway] sendAppBundleAfc() creating directory: \(remoteAppPath)")
            _ = remoteAppPath.withCString { dirPtr in
                afc_make_directory(client, dirPtr)
            }

            let fileManager = FileManager.default
            guard let enumerator = fileManager.enumerator(
                at: appURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            ) else {
                throw IdeviceGatewayError(.serviceError, reason: "Failed to enumerate \(appURL.path)")
            }

            for case let fileURL as URL in enumerator {
                let relativePath = fileURL.path.replacingOccurrences(of: appURL.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let remoteItemPath = "\(remoteAppPath)/\(relativePath)"

                var isDirectory: ObjCBool = false
                fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory)

                if isDirectory.boolValue {
                    _ = remoteItemPath.withCString { pathPtr in
                        afc_make_directory(client, pathPtr)
                    }
                } else {
                    var fileHandle: OpaquePointer? = nil
                    let openErr = remoteItemPath.withCString { pathPtr in
                        afc_file_open(client, pathPtr, AfcFopenMode(rawValue: 4), &fileHandle)
                    }
                    if let openErr = openErr {
                        let msg = self.getErrorMessage(from: openErr)
                        defer { idevice_error_free(openErr) }
                        throw IdeviceGatewayError(.serviceError, reason: "Failed to open remote AFC file \(remoteItemPath): \(msg)")
                    }
                    defer {
                        if let fileHandle = fileHandle {
                            afc_file_close(fileHandle)
                        }
                    }

                    let fileData = try Data(contentsOf: fileURL, options: .alwaysMapped)
                    if !fileData.isEmpty {
                        try fileData.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                            if let baseAddress = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                                let writeErr = afc_file_write(fileHandle, baseAddress, fileData.count)
                                if let writeErr = writeErr {
                                    let msg = self.getErrorMessage(from: writeErr)
                                    defer { idevice_error_free(writeErr) }
                                    throw IdeviceGatewayError(.serviceError, reason: "Failed to write to AFC file \(remoteItemPath): \(msg)")
                                }
                            }
                        }
                    }
                }
            }
            debugLog("[IdeviceGateway] sendAppBundleAfc() uploaded \(appURL.lastPathComponent) successfully")
        }
    }

    private func syncInstallAppBundle(bundleId: String, appName: String) throws {
        debugLog("[IdeviceGateway] installAppBundle() called, bundleId: \(bundleId), appName: \(appName)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: installation_proxy_connect_rsd,
            connectLockdown: installation_proxy_connect,
            cleanup: installation_proxy_client_free,
            serviceName: "instproxy"
        ) { client in
            let path = "\(MinimuxerConstants.pkgPath)/\(bundleId)/\(appName)"
            try path.withCString { pathPtr in
                verboseLog("[IdeviceGateway] installAppBundle() calling installation_proxy_install for path: \(path)")
                let options = plist_new_dict()
                defer { plist_free(options) }
                plist_dict_set_item(options, "PackageType", plist_new_string("Developer"))

                let installErr = installation_proxy_install(client, pathPtr, options)
                if let installErr = installErr {
                    let msg = self.getErrorMessage(from: installErr)
                    debugLog("[IdeviceGateway] installAppBundle() installation_proxy_install failed: \(msg)")
                    defer { idevice_error_free(installErr) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to install App directory, error: (\(msg))")
                }
                debugLog("[IdeviceGateway] installAppBundle() installation_proxy_install succeeded")
            }
        }
    }

    private func getAppPaths(appId: String) throws -> (container: String, bundlePath: String, executableName: String?) {
        debugLog("[IdeviceGateway] getAppPaths() called, appId: \(appId)")
        return try performWithEitherService(
            connectRP: installation_proxy_connect_rsd,
            connectLockdown: installation_proxy_connect,
            cleanup: installation_proxy_client_free,
            serviceName: "instproxy"
        ) { client in
            var outResult: UnsafeMutableRawPointer? = nil
            var outLen: Int = 0
            
            try appId.withCString { appPtr in
                var bundleIds: [UnsafePointer<Int8>?] = [appPtr]
                verboseLog("[IdeviceGateway] getAppPaths() calling installation_proxy_get_apps")
                let err = installation_proxy_get_apps(client, nil, &bundleIds, 1, &outResult, &outLen)
                if let err = err {
                    let msg = self.getErrorMessage(from: err)
                    debugLog("[IdeviceGateway] getAppPaths() installation_proxy_get_apps failed: \(msg)")
                    defer { idevice_error_free(err) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to lookup app paths, error: (\(msg))")
                }
            }
            
            verboseLog("[IdeviceGateway] getAppPaths() installation_proxy_get_apps returned outLen: \(outLen)")
            guard let resultPtr = outResult, outLen > 0 else {
                verboseLog("[IdeviceGateway] getAppPaths() app not found")
                throw IdeviceGatewayError(.serviceError, reason: "App not found: \(appId)")
            }
            
            let plistArray = resultPtr.assumingMemoryBound(to: plist_t?.self)
            var container = ""
            var bundlePath = ""
            var executableName: String? = nil
            
            for i in 0..<outLen {
                if let plistVal = plistArray[i] {
                    // Container
                    let containerPlist = plist_dict_get_item(plistVal, "Container")
                    if let containerPlist = containerPlist {
                        if let ptr = getRustPlistString(containerPlist) {
                            container = ptr
                            verboseLog("[IdeviceGateway] getAppPaths() found Container path: \(container)")
                        }
                    }
                    
                    // Path
                    let pathPlist = plist_dict_get_item(plistVal, "Path")
                    if let pathPlist = pathPlist {
                        if let ptr = getRustPlistString(pathPlist) {
                            bundlePath = ptr
                            verboseLog("[IdeviceGateway] getAppPaths() found Path: \(bundlePath)")
                        }
                    }

                    // CFBundleExecutable
                    let execPlist = plist_dict_get_item(plistVal, "CFBundleExecutable")
                    if let execPlist = execPlist {
                        if let ptr = getRustPlistString(execPlist) {
                            executableName = ptr
                            verboseLog("[IdeviceGateway] getAppPaths() found CFBundleExecutable: \(executableName ?? "")")
                        }
                    }
                }
            }
            free(outResult)
            
            if container.isEmpty || bundlePath.isEmpty {
                debugLog("[IdeviceGateway] getAppPaths() container or bundlePath is empty")
                throw IdeviceGatewayError(.serviceError, reason: "Failed to resolve app paths")
            }
            return (container, bundlePath, executableName)
        }
    }
    
    @discardableResult
    private func sendDebugProxyCommand(client: OpaquePointer, name: String, args: [String]) throws -> String? {
        debugLog("[IdeviceGateway] sendDebugProxyCommand() called, name: \(name), args: \(args)")
        return try name.withCString { namePtr in
            var argPtrs = args.map { UnsafePointer<Int8>(strdup($0)) }
            defer {
                for ptr in argPtrs {
                    free(UnsafeMutablePointer(mutating: ptr))
                }
            }
            
            let cmdHandle = debugserver_command_new(namePtr, &argPtrs, UInt(argPtrs.count))
            if let cmdHandle = cmdHandle {
                defer { debugserver_command_free(cmdHandle) }
                var response: UnsafeMutablePointer<Int8>? = nil
                verboseLog("[IdeviceGateway] sendDebugProxyCommand() sending command \(name)")
                let sendErr = debug_proxy_send_command(client, cmdHandle, &response)
                if let sendErr = sendErr {
                    let msg = self.getErrorMessage(from: sendErr)
                    debugLog("[IdeviceGateway] sendDebugProxyCommand() failed for command \(name): \(msg)")
                    defer { idevice_error_free(sendErr) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to send command to debug proxy: \(name), error: (\(msg))")
                }
                if let response = response {
                    let respStr = String(cString: response)
                    verboseLog("[IdeviceGateway] sendDebugProxyCommand() got response: \(respStr)")
                    free(response)
                    return respStr
                } else {
                    debugLog("[IdeviceGateway] sendDebugProxyCommand() got empty response")
                    return nil
                }
            } else {
                debugLog("[IdeviceGateway] sendDebugProxyCommand() failed to construct command \(name)")
                throw IdeviceGatewayError(.serviceError, reason: "Failed to construct debug proxy command: \(name)")
            }
        }
    }
    
    private func startDebugserverService() throws -> UInt16 {
        var port: UInt16 = 0
        var ssl: Bool = false

        try performWithEitherService(
            connectRP: lockdownd_connect_rsd,
            connectLockdown: lockdownd_connect,
            cleanup: lockdownd_client_free,
            serviceName: "lockdownd"
        ) { lockdownClient in
            verboseLog("[IdeviceGateway] starting debugserver service")
            let err = "com.apple.debugserver".withCString { serviceNamePtr in
                return lockdownd_start_service(lockdownClient, serviceNamePtr, &port, &ssl)
            }
            if let err = err {
                let msg = self.getErrorMessage(from: err)
                debugLog("[IdeviceGateway] failed to start debugserver: \(msg)")
                defer { idevice_error_free(err) }
                throw IdeviceGatewayError(.serviceError, reason: "Failed to start debugserver service, error: (\(msg))")
            }
        }

        debugLog("[IdeviceGateway] debugserver started on port: \(port), ssl: \(ssl)")
        return port
    }

    private func connectDebugProxy(port: UInt16) throws -> OpaquePointer {
        var addr: OpaquePointer? = nil
        let addrErr = idevice_usbmuxd_default_addr_new(&addr)
        if let addrErr = addrErr {
            debugLog("[IdeviceGateway] connectDebugProxy default_addr_new failed")
            defer { idevice_error_free(addrErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to get usbmuxd default addr")
        }
        guard let addr = addr else {
            throw IdeviceGatewayError(.connectionFailed, reason: "Usbmuxd default addr was nil")
        }
        defer { idevice_usbmuxd_addr_free(addr) }

        var conn: OpaquePointer? = nil
        let connErr = idevice_usbmuxd_new_default_connection(0, &conn)
        if let connErr = connErr {
            debugLog("[IdeviceGateway] connectDebugProxy new_default_connection failed")
            defer { idevice_error_free(connErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to create usbmuxd connection")
        }
        guard let conn = conn else {
            throw IdeviceGatewayError(.connectionFailed, reason: "Usbmuxd connection was nil")
        }
        defer { idevice_usbmuxd_connection_free(conn) }

        var devices: UnsafeMutablePointer<OpaquePointer?>? = nil
        var count: Int32 = 0
        let devErr = idevice_usbmuxd_get_devices(conn, &devices, &count)
        if let devErr = devErr {
            debugLog("[IdeviceGateway] connectDebugProxy get_devices failed")
            defer { idevice_error_free(devErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to list usbmuxd devices")
        }
        guard count > 0, let devicesPtr = devices, let firstDev = devicesPtr.pointee else {
            throw IdeviceGatewayError(.connectionFailed, reason: "No devices found on usbmuxd")
        }
        defer { idevice_usbmuxd_device_list_free(devices, count) }

        let deviceID = idevice_usbmuxd_device_get_device_id(firstDev)
        var debugDevice: OpaquePointer? = nil
        let connectErr = "minimuxer-debug".withCString { labelPtr in
            idevice_usbmuxd_connect_to_device(conn, deviceID, port, labelPtr, &debugDevice)
        }
        if let connectErr = connectErr {
            debugLog("[IdeviceGateway] connectDebugProxy connect_to_device failed")
            defer { idevice_error_free(connectErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to connect to debugserver port \(port)")
        }
        guard let debugDevice = debugDevice else {
            throw IdeviceGatewayError(.connectionFailed, reason: "Debug device handle was nil")
        }
        defer { idevice_free(debugDevice) }

        var stream: OpaquePointer? = nil
        let streamErr = idevice_to_stream(debugDevice, &stream)
        if let streamErr = streamErr {
            debugLog("[IdeviceGateway] connectDebugProxy idevice_to_stream failed")
            defer { idevice_error_free(streamErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to convert device connection to stream")
        }
        guard let stream = stream else {
            throw IdeviceGatewayError(.serviceError, reason: "Stream was nil")
        }

        var debugProxyClient: OpaquePointer? = nil
        let proxyErr = debug_proxy_new(stream, &debugProxyClient)
        if let proxyErr = proxyErr {
            let msg = self.getErrorMessage(from: proxyErr)
            debugLog("[IdeviceGateway] connectDebugProxy debug_proxy_new failed: \(msg)")
            defer { idevice_error_free(proxyErr) }
            idevice_stream_free(stream)
            throw IdeviceGatewayError(.serviceError, reason: "Failed to create debug proxy client, error: (\(msg))")
        }
        guard let debugProxyClient = debugProxyClient else {
            idevice_stream_free(stream)
            throw IdeviceGatewayError(.serviceError, reason: "Debug proxy client was nil")
        }
        return debugProxyClient
    }

    private func launchAppPre17(appId: String) throws {
        debugLog("[IdeviceGateway] launchAppPre17() called for appId: \(appId)")
        let (container, bundlePath, _) = try getAppPaths(appId: appId)

        let port = try startDebugserverService()
        let debugProxyClient = try connectDebugProxy(port: port)
        defer { debug_proxy_free(debugProxyClient) }

        verboseLog("[IdeviceGateway] launchAppPre17() configuring debug proxy workspace")
        try self.sendDebugProxyCommand(client: debugProxyClient, name: "QSetMaxPacketSize", args: ["\(MinimuxerConstants.maxPacketSize)"])
        try self.sendDebugProxyCommand(client: debugProxyClient, name: "QSetWorkingDir", args: [container])

        try bundlePath.withCString { bundlePathPtr in
            var argvptrs: [UnsafePointer<Int8>?] = [bundlePathPtr, bundlePathPtr]
            var response: UnsafeMutablePointer<Int8>? = nil
            verboseLog("[IdeviceGateway] launchAppPre17() setting argv for \(bundlePath)")
            let argvErr = debug_proxy_set_argv(debugProxyClient, &argvptrs, UInt(argvptrs.count), &response)
            if let argvErr = argvErr {
                let msg = self.getErrorMessage(from: argvErr)
                debugLog("[IdeviceGateway] launchAppPre17() debug_proxy_set_argv failed: \(msg)")
                defer { idevice_error_free(argvErr) }
                throw IdeviceGatewayError(.serviceError, reason: "Failed to set debug proxy argv, error: (\(msg))")
            }
            if let response = response {
                let respStr = String(cString: response)
                verboseLog("[IdeviceGateway] launchAppPre17() argv response: \(respStr)")
                free(response)
            }
        }

        verboseLog("[IdeviceGateway] launchAppPre17() launching application")
        try self.sendDebugProxyCommand(client: debugProxyClient, name: "qLaunchSuccess", args: [])
        try self.sendDebugProxyCommand(client: debugProxyClient, name: "D", args: [])
        debugLog("[IdeviceGateway] launchAppPre17() app launched successfully")
    }

    private func syncDebugApp(appId: String) throws {
        debugLog("[IdeviceGateway] debugApp() called, appId: \(appId), mode: .\(pairingFileType)")
        try verifyInitialized()

        if pairingFileType == .lockdown {
            verboseLog("[IdeviceGateway] debugApp() attempting legacy lockdownd debugserver via launchAppPre17")
            try launchAppPre17(appId: appId)
        } else {
            let (_, bundlePath, executableName) = try getAppPaths(appId: appId)
            let configuration = connectionConfigurationSnapshot(for: .rppairing)
            try performWithService(
                configuration: configuration,
                connect: debug_proxy_connect_rsd,
                cleanup: debug_proxy_free,
                serviceName: "debug proxy"
            ) { client in
                guard let pid = try self.findProcessPID(
                    appId: appId,
                    bundlePath: bundlePath.isEmpty ? nil : bundlePath,
                    executableName: executableName,
                    sendCommand: { name, args in
                        try self.sendDebugProxyCommand(client: client, name: name, args: args)
                    }
                ) else {
                    let targetName = executableName ?? appId
                    throw IdeviceGatewayError(
                        .serviceError,
                        reason: "App '\(targetName)' is not running. Please open the app and keep it in the background, then enable JIT."
                    )
                }
                if pid > 0 {
                    debugLog("[IdeviceGateway] Attaching to PID \(pid) for JIT...")
                    let commands = [("vAttach;\(String(format: "%x", pid))", [String]()), ("D", [String]())]
                    for (name, args) in commands {
                        try self.sendDebugProxyCommand(client: client, name: name, args: args)
                    }
                }
                debugLog("[IdeviceGateway] debugApp() successfully attached and detached for \(executableName ?? appId) (PID: \(pid))")
            }
        }
    }

    private func syncDebugProcess(pid: UInt32) throws {
        debugLog("[IdeviceGateway] debugProcess() called, pid: \(pid), mode: .\(pairingFileType)")
        try verifyInitialized()
        if pairingFileType == .rppairing {
            let configuration = connectionConfigurationSnapshot(for: .rppairing)
            try performWithService(
                configuration: configuration,
                connect: debug_proxy_connect_rsd,
                cleanup: debug_proxy_free,
                serviceName: "debug proxy"
            ) { client in
                let commands = [("vAttach;\(String(format: "%x", pid))", [String]()), ("D", [String]())]
                for (name, args) in commands {
                    try self.sendDebugProxyCommand(client: client, name: name, args: args)
                }
            }
        } else {
            throw IdeviceGatewayError(.unsupportedOperation, reason: "Attaching to process by PID is only supported in .rppairing mode")
        }
    }

    private func syncDumpProfiles(docsPath: String) throws -> String {
        debugLog("[IdeviceGateway] dumpProfiles() called, docsPath: \(docsPath)")
        try verifyInitialized()
        return try performWithEitherService(
            connectRP: misagent_connect_rsd,
            connectLockdown: misagent_connect,
            cleanup: misagent_client_free,
            serviceName: "misagent"
        ) { client in
            var outProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>? = nil
            var outProfilesLen: UnsafeMutablePointer<Int>? = nil
            var outCount: Int = 0

            verboseLog("[IdeviceGateway] dumpProfiles() calling misagent_copy_all")
            let copyErr = misagent_copy_all(client, &outProfiles, &outProfilesLen, &outCount)
            if let copyErr = copyErr {
                let msg = self.getErrorMessage(from: copyErr)
                debugLog("[IdeviceGateway] dumpProfiles() misagent_copy_all failed: \(msg)")
                defer { idevice_error_free(copyErr) }
                throw IdeviceGatewayError(.serviceError, reason: "Failed to copy profiles from misagent, error: (\(msg))")
            }

            let path = docsPath.hasPrefix("file://") ? String(docsPath.dropFirst(7)) : docsPath
            let dumpDir = path.hasSuffix("/Profiles") || path.hasSuffix("/Profiles/") ? path : "\(path)/Profiles"
            verboseLog("[IdeviceGateway] dumpProfiles() writing profiles to: \(dumpDir), count: \(outCount)")
            try? FileManager.default.createDirectory(atPath: dumpDir, withIntermediateDirectories: true)

            if let outProfiles = outProfiles, let outProfilesLen = outProfilesLen, outCount > 0 {
                let xmlPrefix = "<?xml version=".data(using: .utf8)!
                let xmlSuffix = "</plist>".data(using: .utf8)!

                for i in 0..<outCount {
                    guard let profPtr = outProfiles[i] else { continue }
                    let len = outProfilesLen[i]
                    let profileData = Data(bytes: profPtr, count: len)

                    guard let prefixRange = profileData.range(of: xmlPrefix) else { continue }
                    guard let suffixRange = profileData.range(of: xmlSuffix, options: [], in: prefixRange.lowerBound..<profileData.count) else { continue }

                    let plistBytes = profileData.subdata(in: prefixRange.lowerBound..<suffixRange.upperBound)

                    if let innerPlist = try? PropertyListSerialization.propertyList(from: plistBytes, options: [], format: nil) as? [String: Any],
                       let uuid = innerPlist["UUID"] as? String {
                        try? profileData.write(to: URL(fileURLWithPath: "\(dumpDir)/\(uuid).mobileprovision"))
                        try? plistBytes.write(to: URL(fileURLWithPath: "\(dumpDir)/\(uuid).plist"))
                    } else {
                        try? profileData.write(to: URL(fileURLWithPath: "\(dumpDir)/unknown_\(i).mobileprovision"))
                    }
                }
                misagent_free_profiles(outProfiles, outProfilesLen, outCount)
            }
            debugLog("[IdeviceGateway] dumpProfiles() complete")
            return dumpDir
        }
    }

    private func syncPerformHeartbeat(interval: UInt64, newInterval: UnsafeMutablePointer<UInt64>) throws {
       debugLog("[IdeviceGateway] performHeartbeat() called, interval: \(interval)")
       try verifyInitialized()
       try performWithEitherService(
           connectRP: heartbeat_connect_rsd,
           connectLockdown: heartbeat_connect,
           cleanup: heartbeat_client_free,
           serviceName: "heartbeat"
       ) { client in
           verboseLog("[IdeviceGateway] performHeartbeat() calling heartbeat_get_marco")
           let getErr = heartbeat_get_marco(client, interval, newInterval)
           if let getErr = getErr {
               let msg = self.getErrorMessage(from: getErr)
               debugLog("[IdeviceGateway] performHeartbeat() heartbeat_get_marco failed: \(msg)")
               defer { idevice_error_free(getErr) }
               throw IdeviceGatewayError(.serviceError, reason: "Heartbeat receive failed, error: (\(msg))")
           }
           verboseLog("[IdeviceGateway] performHeartbeat() calling heartbeat_send_polo")
           let sendErr = heartbeat_send_polo(client)
           if let sendErr = sendErr {
               let msg = self.getErrorMessage(from: sendErr)
               debugLog("[IdeviceGateway] performHeartbeat() heartbeat_send_polo failed: \(msg)")
               defer { idevice_error_free(sendErr) }
               throw IdeviceGatewayError(.serviceError, reason: "Heartbeat send failed, error: (\(msg))")
           }
           debugLog("[IdeviceGateway] performHeartbeat() succeeded, newInterval: \(newInterval.pointee)")
       }
    }

    private func syncMountPersonalizedDdi(image: Data, trustcache: Data, manifest: Data) throws {
        debugLog("[IdeviceGateway] mountPersonalizedDdi() called, image size: \(image.count), trustcache size: \(trustcache.count), manifest size: \(manifest.count)")
        try verifyInitialized()

        if pairingFileType == .rppairing {
            try mountPersonalizedDdiRsd(image: image, trustcache: trustcache, manifest: manifest)
            return
        }

        try mountPersonalizedDdiIdevice(image: image, trustcache: trustcache, manifest: manifest)
    }

    private func mountPersonalizedDdiRsd(image: Data, trustcache: Data, manifest: Data) throws {
        let configuration = connectionConfigurationSnapshot(for: .rppairing)
        var chipID: UInt64 = 0
        try performWithService(
            configuration: configuration,
            connect: lockdownd_connect_rsd,
            cleanup: { client in lockdownd_client_free(client) },
            serviceName: "lockdownd"
        ) { lockdownClient in
            var plistVal: plist_t? = nil
            verboseLog("[IdeviceGateway] mountPersonalizedDdiRsd() getting UniqueChipID")
            let valErr = lockdownd_get_value(lockdownClient, "UniqueChipID", nil, &plistVal)
            if let valErr = valErr {
                debugLog("[IdeviceGateway] mountPersonalizedDdiRsd() lockdownd_get_value failed")
                defer { idevice_error_free(valErr) }
                throw IdeviceGatewayError(.serviceError, reason: "Failed to get UniqueChipID")
            }
            if let plistVal = plistVal {
                defer { plist_free(plistVal) }
                var val: UInt64 = 0
                plist_get_uint_val(plistVal, &val)
                chipID = val
                verboseLog("[IdeviceGateway] mountPersonalizedDdiRsd() got chipID: \(chipID)")
            }
        }

        try performWithService(
            configuration: configuration,
            connect: image_mounter_connect_rsd,
            cleanup: image_mounter_free,
            serviceName: "image mounter"
        ) { mounterClient in
//            if try isDeveloperDiskImageMounted(mounterClient: mounterClient) {
//                verboseLog("[IdeviceGateway] DeveloperDiskImage already mounted. Bypassing personalization.")
//                return
//            }
            try image.withUnsafeBytes { imgBuf in
                try trustcache.withUnsafeBytes { tcBuf in
                    try manifest.withUnsafeBytes { manBuf in
                        verboseLog("[IdeviceGateway] mountPersonalizedDdiRsd() mounting image on Remote Pairing client")
                        let mountErr = image_mounter_mount_personalized_rsd(
                            mounterClient,
                            adapter,
                            handshake,
                            imgBuf.bindMemory(to: UInt8.self).baseAddress,
                            image.count,
                            tcBuf.bindMemory(to: UInt8.self).baseAddress,
                            trustcache.count,
                            manBuf.bindMemory(to: UInt8.self).baseAddress,
                            manifest.count,
                            nil,
                            chipID
                        )
                        if let mountErr = mountErr {
                            let msg = self.getErrorMessage(from: mountErr)
                            debugLog("[IdeviceGateway] mountPersonalizedDdiRsd() mount failed: code=\(mountErr.pointee.code), message=\(msg)")
                            defer { idevice_error_free(mountErr) }
                            throw IdeviceGatewayError(.serviceError, reason: "Failed to mount personalized DDI, error: (\(msg))")
                        }
                        debugLog("[IdeviceGateway] mountPersonalizedDdiRsd() mount succeeded")
                    }
                }
            }
        }
    }

    private func mountPersonalizedDdiIdevice(image: Data, trustcache: Data, manifest: Data) throws {
        verboseLog("[IdeviceGateway] mountPersonalizedDdiIdevice() starting traditional/TCP provider mounting")

        let configuration = connectionConfigurationSnapshot(for: .lockdown)
        try requireCurrentConnectionConfiguration(configuration)
        guard let deviceEndpointIp = configuration.endpointIP else {
            debugLog("[IdeviceGateway] mountPersonalizedDdiIdevice() failed because deviceEndpointIp is nil")
            throw IdeviceGatewayError(.deviceEndpointIpNotAvailable)
        }



        guard let pairingFileData = self.pairingFileData else {
            debugLog("[IdeviceGateway] error: pairingFileData is nil")
            throw IdeviceGatewayError(.connectionFailed, reason: "pairingFileData is nil")
        }

        var tempPairingFile: OpaquePointer? = nil
        let parseErr = pairingFileData.withUnsafeBytes { buf in
            return idevice_pairing_file_from_bytes(buf.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt(pairingFileData.count), &tempPairingFile)
        }
        if let parseErr = parseErr {
            let msg = self.getErrorMessage(from: parseErr)
            debugLog("[IdeviceGateway] error: Failed to parse temporary pairing file: \(msg)")
            defer { safeFreeError(parseErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to parse temporary pairing file: \(msg)")
        }
        guard let tempPairingFile = tempPairingFile else {
            throw IdeviceGatewayError(.connectionFailed, reason: "Temporary pairing file was nil")
        }

        verboseLog("[IdeviceGateway] creating TCP provider to \(deviceEndpointIp):\(configuration.port)...")
        var provider: OpaquePointer? = nil
        let provErr = try withSockaddr(ip: deviceEndpointIp, port: configuration.port) { sockaddrPtr, _ in
            sockaddrPtr.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { reboundPtr in
                return idevice_tcp_provider_new(reboundPtr, tempPairingFile, MinimuxerConstants.appName, &provider)
            }
        }
        if let provErr = provErr {
            debugLog("[IdeviceGateway] error: Failed to create TCP provider")
            defer { safeFreeError(provErr) }
            throw IdeviceGatewayError(.connectionFailed, reason: "Failed to create TCP provider")
        }
        try requireCurrentConnectionConfiguration(configuration)
        guard let provider = provider else {
            debugLog("[IdeviceGateway] error: TCP Provider was nil")
            throw IdeviceGatewayError(.connectionFailed, reason: "TCP Provider was nil")
        }

        var providerToFree: OpaquePointer? = provider
        defer {
            if let ptr = providerToFree {
                idevice_provider_free(ptr)
            }
        }

        var chipID: UInt64 = 0
        do {
            verboseLog("[IdeviceGateway] connecting lockdownd...")
            var lockdownClient: OpaquePointer? = nil
            let connectErr = lockdownd_connect(provider, &lockdownClient)
            if let connectErr = connectErr {
                debugLog("[IdeviceGateway] error: lockdownd_connect failed")
                providerToFree = nil
                defer { idevice_error_free(connectErr) }
                throw IdeviceGatewayError(.noConnection)
            }
            try requireCurrentConnectionConfiguration(configuration)
            guard let lockdownClient = lockdownClient else {
                debugLog("[IdeviceGateway] error: lockdownClient was nil after connect")
                throw IdeviceGatewayError(.noConnection)
            }
            defer {
                verboseLog("[IdeviceGateway] mountPersonalizedDdiIdevice() freeing lockdown client before mounter connect")
                lockdownd_client_free(lockdownClient)
            }

            var plistVal: plist_t? = nil
            verboseLog("[IdeviceGateway] querying UniqueChipID from lockdown...")
            let valErr = lockdownd_get_value(lockdownClient, "UniqueChipID", nil, &plistVal)
            if let valErr = valErr {
                verboseLog("[IdeviceGateway] No existing lockdown session exists, starting new session...")
                idevice_error_free(valErr)
                var pf: OpaquePointer? = nil
                let getPfErr = idevice_provider_get_pairing_file(provider, &pf)
                if let getPfErr = getPfErr {
                    defer { idevice_error_free(getPfErr) }
                    throw IdeviceGatewayError(.connectionFailed, reason: "Failed to get pairing file for session retry")
                }
                guard let pf = pf else {
                    throw IdeviceGatewayError(.connectionFailed, reason: "Pairing file nil for session retry")
                }
                defer { idevice_pairing_file_free(pf) }
                let sessionErr = lockdownd_start_session(lockdownClient, pf)
                if let sessionErr = sessionErr {
                    debugLog("[IdeviceGateway] error: lockdownd_start_session failed")
                    defer { idevice_error_free(sessionErr) }
                    throw IdeviceGatewayError(.noConnection)
                }
                verboseLog("[IdeviceGateway] session started. Querying UniqueChipID again...")
                let valErr2 = lockdownd_get_value(lockdownClient, "UniqueChipID", nil, &plistVal)
                if let valErr2 = valErr2 {
                    debugLog("[IdeviceGateway] error: lockdownd_get_value failed with session too")
                    defer { idevice_error_free(valErr2) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to get UniqueChipID")
                }
            }
            try requireCurrentConnectionConfiguration(configuration)
            if let plistVal = plistVal {
                defer { plist_free(plistVal) }
                if plist_dict_get_item(plistVal, "Error") != nil {
                    debugLog("[IdeviceGateway] error: UniqueChipID returned error plist")
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to get UniqueChipID: Prohibited")
                }
                var val: UInt64 = 0
                plist_get_uint_val(plistVal, &val)
                chipID = val
                verboseLog("[IdeviceGateway] UniqueChipID (chipID) = \(chipID)")
            }
        }

        verboseLog("[IdeviceGateway] connecting to image mounter service...")
        var mounterClient: OpaquePointer? = nil
        let mounterConnectErr = image_mounter_connect(provider, &mounterClient)
        if let mounterConnectErr = mounterConnectErr {
            debugLog("[IdeviceGateway] error: image_mounter_connect failed")
            providerToFree = nil
            defer { idevice_error_free(mounterConnectErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to connect to image mounter")
        }
        try requireCurrentConnectionConfiguration(configuration)
        guard let mounterClient = mounterClient else {
            debugLog("[IdeviceGateway] error: mounterClient was nil")
            throw IdeviceGatewayError(.serviceError, reason: "Mounter client was nil")
        }
        defer { image_mounter_free(mounterClient) }

//        if try isDeveloperDiskImageMounted(mounterClient: mounterClient) {
//            verboseLog("[IdeviceGateway] DeveloperDiskImage already mounted. Bypassing personalization.")
//            return
//        }

        try image.withUnsafeBytes { imgBuf in
            try trustcache.withUnsafeBytes { tcBuf in
                try manifest.withUnsafeBytes { manBuf in
                    try requireCurrentConnectionConfiguration(configuration)
                    verboseLog("[IdeviceGateway] mountPersonalizedDdiIdevice() mounting personalized image via idevice")
                    let mountErr = image_mounter_mount_personalized(
                        mounterClient,
                        provider,
                        imgBuf.bindMemory(to: UInt8.self).baseAddress,
                        image.count,
                        tcBuf.bindMemory(to: UInt8.self).baseAddress,
                        trustcache.count,
                        manBuf.bindMemory(to: UInt8.self).baseAddress,
                        manifest.count,
                        nil,
                        chipID
                    )
                    if let mountErr = mountErr {
                        let msg = self.getErrorMessage(from: mountErr)
                        debugLog("[IdeviceGateway] mountPersonalizedDdiIdevice() mount failed: code=\(mountErr.pointee.code), message=\(msg)")
                        defer { idevice_error_free(mountErr) }
                        throw IdeviceGatewayError(.serviceError, reason: "Failed to mount personalized DDI, error: (\(msg))")
                    }
                    verboseLog("[IdeviceGateway] mountPersonalizedDdiIdevice() mount succeeded")
                }
            }
        }
        try requireCurrentConnectionConfiguration(configuration)
    }

    private func syncIsDDIMounted() throws -> Bool {
        debugLog("[IdeviceGateway] isDDIMounted() called")
        try verifyInitialized()
        return try performWithEitherService(
            connectRP: image_mounter_connect_rsd,
            connectLockdown: image_mounter_connect,
            cleanup: image_mounter_free,
            serviceName: "image mounter"
        ) { client in
            try isDeveloperDiskImageMounted(mounterClient: client)
        }
    }

    private func isDeveloperDiskImageMounted(mounterClient: OpaquePointer) throws -> Bool {
        var devicesPtr: UnsafeMutablePointer<plist_t?>? = nil
        var devicesLen: Int = 0
        let err = image_mounter_copy_devices(mounterClient, &devicesPtr, &devicesLen)
        if let err = err {
            let ffiErr = err.pointee
            let code = ffiErr.code
            let subCode = ffiErr.sub_code
            var msg = ""
            if let msgPtr = ffiErr.message {
                msg = String(cString: msgPtr)
            }
            debugLog("[IdeviceGateway] copy_devices failed: code=\(code), subCode=\(subCode), message=\(msg)")
            defer { idevice_error_free(err) }
            return false
        }
        guard let devicesPtr = devicesPtr, devicesLen > 0 else {
            return false
        }
        defer {
            for i in 0..<devicesLen {
                if let p = devicesPtr[i] {
                    plist_free(p)
                }
            }
            free(devicesPtr)
        }
        
        for i in 0..<devicesLen {
            guard let p = devicesPtr[i],
                  let xml = plistNodeToData(p),
                  let dict = try? PropertyListSerialization.propertyList(from: xml, options: [], format: nil) as? [String: Any]
            else { continue }
            
            let mountPath = dict["MountPath"] as? String
            let imageType = dict["PersonalizedImageType"] as? String
            let diskType = dict["DiskImageType"] as? String
            
            let mountPathMatches = mountPath == "/System/Developer"
            let imageTypeMatches = imageType == "DeveloperDiskImage"
            let diskTypeMatches = (diskType == nil || diskType == "Personalized")
            
            if mountPathMatches && imageTypeMatches && diskTypeMatches {
                return true
            }
        }
        return false
    }

    private func plistNodeToData(_ node: plist_t) -> Data? {
        var xmlPtr: UnsafeMutablePointer<Int8>? = nil
        var xmlLen: UInt32 = 0
        let err = plist_to_xml(node, &xmlPtr, &xmlLen)
        guard err == PLIST_ERR_SUCCESS, let xmlPtr else {
            return nil
        }
        defer { free(xmlPtr) }
        return Data(bytes: xmlPtr, count: Int(xmlLen))
    }

    private func syncMountDeveloperImage(image: Data, signature: Data) throws {
        debugLog("[IdeviceGateway] mountDeveloperImage() called, image size: \(image.count), signature size: \(signature.count)")
        try verifyInitialized()
        try performWithEitherService(
            connectRP: image_mounter_connect_rsd,
            connectLockdown: image_mounter_connect,
            cleanup: image_mounter_free,
            serviceName: "image mounter"
        ) { client in
            // 1. Upload
            try image.withUnsafeBytes { imgBuf in
                try signature.withUnsafeBytes { sigBuf in
                    verboseLog("[IdeviceGateway] mountDeveloperImage() uploading image")
                    let uploadErr = image_mounter_upload_image(
                        client,
                        "Developer",
                        imgBuf.bindMemory(to: UInt8.self).baseAddress,
                        image.count,
                        sigBuf.bindMemory(to: UInt8.self).baseAddress,
                        signature.count
                    )
                    if let uploadErr = uploadErr {
                        let msg = self.getErrorMessage(from: uploadErr)
                        debugLog("[IdeviceGateway] mountDeveloperImage() upload failed: \(msg)")
                        defer { idevice_error_free(uploadErr) }
                        throw IdeviceGatewayError(.serviceError, reason: "Failed to upload developer image, error: (\(msg))")
                    }
                    debugLog("[IdeviceGateway] mountDeveloperImage() upload succeeded")
                }
            }

            // 2. Mount
            try signature.withUnsafeBytes { sigBuf in
                verboseLog("[IdeviceGateway] mountDeveloperImage() mounting image")
                let mountErr = image_mounter_mount_image(
                    client,
                    "Developer",
                    sigBuf.bindMemory(to: UInt8.self).baseAddress,
                    signature.count,
                    nil,
                    0,
                    nil
                )
                if let mountErr = mountErr {
                    let msg = self.getErrorMessage(from: mountErr)
                    debugLog("[IdeviceGateway] mountDeveloperImage() mount failed: code=\(mountErr.pointee.code), message=\(msg)")
                    defer { idevice_error_free(mountErr) }
                    throw IdeviceGatewayError(.serviceError, reason: "Failed to mount developer image, error: (\(msg))")
                }
                debugLog("[IdeviceGateway] mountDeveloperImage() mount succeeded")
            }
        }
    }

    private func generatePairingFile(hostName: String) throws -> (OpaquePointer, String) {
        var rpf: OpaquePointer? = nil
        verboseLog("[IdeviceGateway] generatePairingFile() generating pairing file")
        let genErr = rp_pairing_file_generate(hostName, &rpf)
        if let genErr = genErr {
            debugLog("[IdeviceGateway] generatePairingFile() rp_pairing_file_generate failed")
            defer { idevice_error_free(genErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to generate pairing file")
        }
        guard let rpf = rpf else {
            throw IdeviceGatewayError(.serviceError, reason: "Generated pairing file is nil")
        }

        var dataPtr: UnsafeMutablePointer<UInt8>? = nil
        var dataLen: UInt = 0
        verboseLog("[IdeviceGateway] generatePairingFile() serializing pairing file to bytes")
        let toBytesErr = rp_pairing_file_to_bytes(rpf, &dataPtr, &dataLen)
        if let toBytesErr = toBytesErr {
            debugLog("[IdeviceGateway] generatePairingFile() rp_pairing_file_to_bytes failed")
            defer { idevice_error_free(toBytesErr) }
            rp_pairing_file_free(rpf)
            throw IdeviceGatewayError(.serviceError, reason: "Failed to serialize pairing file to bytes")
        }

        var identifier = ""
        if let dataPtr = dataPtr {
            let plistData = Data(bytes: dataPtr, count: Int(dataLen))
            idevice_data_free(dataPtr, dataLen)
            if let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] {
                identifier = plist["identifier"] as? String ?? ""
                verboseLog("[IdeviceGateway] generatePairingFile() parsed identifier: \(identifier)")
            }
        }

        if identifier.isEmpty {
            debugLog("[IdeviceGateway] generatePairingFile() failed: parsed identifier is empty")
            rp_pairing_file_free(rpf)
            throw IdeviceGatewayError(.serviceError, reason: "Failed to parse identifier from pairing file")
        }

        return (rpf, identifier)
    }


    private func finalizeAndSavePairedDevice(
        rpf: OpaquePointer,
        hostName: String,
        hostModel: String,
        outPath: String,
        fallbackUdid: String,
        initialAltIrk: [UInt8]? = nil
    ) throws -> PairedDeviceRecord {
        verboseLog("[IdeviceGateway] finalizeAndSavePairedDevice() writing pairing file to: \(outPath)")
        let writeErr = rp_pairing_file_write(rpf, outPath)
        if let writeErr = writeErr {
            debugLog("[IdeviceGateway] finalizeAndSavePairedDevice() rp_pairing_file_write failed")
            defer { idevice_error_free(writeErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to write pairing file to path")
        }

        var pairedDataPtr: UnsafeMutablePointer<UInt8>? = nil
        var pairedDataLen: UInt = 0
        verboseLog("[IdeviceGateway] finalizeAndSavePairedDevice() serializing paired file to bytes")
        let serializeErr = rp_pairing_file_to_bytes(rpf, &pairedDataPtr, &pairedDataLen)
        if let serializeErr = serializeErr {
            debugLog("[IdeviceGateway] finalizeAndSavePairedDevice() rp_pairing_file_to_bytes failed")
            defer { idevice_error_free(serializeErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to serialize paired file")
        }

        var altIrkHex = initialAltIrk?.map { String(format: "%02x", $0) }.joined() ?? ""
        var pairedUdid = ""
        var parsedPairingFile: (any PairingFile)? = nil
        if let pairedDataPtr = pairedDataPtr {
            let plistData = Data(bytes: pairedDataPtr, count: Int(pairedDataLen))
            idevice_data_free(pairedDataPtr, pairedDataLen)
            if let content = String(data: plistData, encoding: .utf8) {
                parsedPairingFile = try? PairingFileParser.parse(content: content)
            }
            if let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] {
                pairedUdid = plist["identifier"] as? String ?? ""
                if let altIrkData = plist["alt_irk"] as? Data {
                    altIrkHex = altIrkData.map { String(format: "%02x", $0) }.joined()
                }
                verboseLog("[IdeviceGateway] finalizeAndSavePairedDevice() parsed pairedUdid: \(pairedUdid), altIrkHex length: \(altIrkHex.count)")
            }
        }

        let resolvedPairingFile: any PairingFile
        if let parsed = parsedPairingFile {
            resolvedPairingFile = parsed
        } else {
            let diskContent = try String(contentsOfFile: outPath, encoding: .utf8)
            resolvedPairingFile = try PairingFileParser.parse(content: diskContent)
        }

        debugLog("[IdeviceGateway] finalizeAndSavePairedDevice() pairing complete")
        return PairedDeviceRecord(
            name: hostName,
            model: hostModel,
            pairingFilePath: outPath,
            pairingFile: resolvedPairingFile
        )
    }

    private func syncStartWirelessPair(
        hostName: String,
        hostModel: String,
        outPath: String,
        resolveFileName: ((String, String) -> String)?,
        onReady: @escaping (String, UInt16, [String: String]) -> Void,
        onPin: @escaping (String) -> Void
    ) throws -> PairedDeviceRecord {
        debugLog("[IdeviceGateway] startWirelessPair() called, hostName: \(hostName), hostModel: \(hostModel), outPath: \(outPath)")

        var handle: OpaquePointer? = nil
        var serviceIdC: UnsafeMutablePointer<CChar>? = nil
        var txtData: UnsafeMutablePointer<UInt8>? = nil
        var txtLen: UInt = 0
        var hostAltIrk = [UInt8](repeating: 0, count: 16)

        verboseLog("[IdeviceGateway] startWirelessPair() calling pairable_host_prepare...")
        let prepareErr = pairable_host_prepare(
            hostName,
            hostModel,
            false,
            &handle,
            &serviceIdC,
            &txtData,
            &txtLen,
            &hostAltIrk
        )

        if let prepareErr = prepareErr {
            debugLog("[IdeviceGateway] startWirelessPair() pairable_host_prepare failed")
            defer { idevice_error_free(prepareErr) }
            throw IdeviceGatewayError(.serviceError, reason: "pairable_host_prepare failed")
        }

        guard let handle = handle, let serviceIdC = serviceIdC else {
            debugLog("[IdeviceGateway] startWirelessPair() handle or serviceId is nil")
            throw IdeviceGatewayError(.serviceError, reason: "Invalid pairable host handle")
        }
        defer { pairable_host_free(handle) }

        let identifier = String(cString: serviceIdC)
        idevice_string_free(serviceIdC)

        var txtRecords: [String: String] = [:]
        if let txtData = txtData, txtLen > 0 {
            let data = Data(bytes: txtData, count: Int(txtLen))
            idevice_data_free(txtData, txtLen)
            if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String] {
                txtRecords = plist
            }
        }

        let acceptor = try TCPAcceptor()
        verboseLog("[IdeviceGateway] startWirelessPair() bound listening socket on port \(acceptor.port), invoking onReady")
        onReady(identifier, acceptor.port, txtRecords)

        verboseLog("[IdeviceGateway] startWirelessPair() waiting for incoming connection via accept()...")
        let clientFd = try acceptor.accept()
        defer { close(clientFd) }

        verboseLog("[IdeviceGateway] startWirelessPair() client connected on fd: \(clientFd), starting handshake via pairable_host_accept_fd...")

        var pairedRpf: OpaquePointer? = nil
        var peerDevicePtr: UnsafeMutablePointer<RpPairingPeerDeviceC>? = nil

        class PinContext {
            let callback: (String) -> Void
            init(_ callback: @escaping (String) -> Void) {
                self.callback = callback
            }
        }
        let pinContextObj = PinContext(onPin)
        let pinContextPtr = Unmanaged.passRetained(pinContextObj).toOpaque()
        defer { Unmanaged<PinContext>.fromOpaque(pinContextPtr).release() }

        let acceptErr = pairable_host_accept_fd(
            handle,
            clientFd,
            { pin, context in
                guard let pin = pin, let context = context else { return }
                let ctxObj = Unmanaged<PinContext>.fromOpaque(context).takeUnretainedValue()
                let pinStr = String(cString: pin)
                verboseLog("[IdeviceGateway] startWirelessPair() received pin: \(pinStr)")
                ctxObj.callback(pinStr)
            },
            pinContextPtr,
            &peerDevicePtr,
            &pairedRpf
        )

        if let acceptErr = acceptErr {
            debugLog("[IdeviceGateway] startWirelessPair() pairable_host_accept_fd failed")
            defer { idevice_error_free(acceptErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Pairing failed or cancelled")
        }

        guard let pairedRpf = pairedRpf else {
            debugLog("[IdeviceGateway] startWirelessPair() pairedRpf is nil")
            throw IdeviceGatewayError(.serviceError, reason: "No pairing file returned")
        }
        defer { rp_pairing_file_free(pairedRpf) }

        var peerName = hostName
        var peerModel = hostModel
        var peerUdid: String? = nil

        if let peer = peerDevicePtr {
            defer { rppairing_peer_device_free(peer) }
            let p = peer.pointee
            if let namePtr = p.name, let str = String(validatingUTF8: namePtr), !str.isEmpty {
                peerName = str
            }
            if let modelPtr = p.model, let str = String(validatingUTF8: modelPtr), !str.isEmpty {
                peerModel = str
            }
            if let udidPtr = p.udid, let str = String(validatingUTF8: udidPtr), !str.isEmpty {
                peerUdid = str
            }
        }

        let finalOutPath = resolveFinalPairingPath(
            outPath: outPath,
            peerName: peerName,
            peerModel: peerModel,
            resolveFileName: resolveFileName
        )
        verboseLog("[IdeviceGateway] startWirelessPair() saving paired device to: \(finalOutPath) (name: '\(peerName)', model: '\(peerModel)')")

        return try finalizeAndSavePairedDevice(
            rpf: pairedRpf,
            hostName: peerName,
            hostModel: peerModel,
            outPath: finalOutPath,
            fallbackUdid: peerUdid ?? identifier,
            initialAltIrk: hostAltIrk
        )
    }

    private func resolveFinalPairingPath(
        outPath: String,
        peerName: String,
        peerModel: String,
        resolveFileName: ((String, String) -> String)?
    ) -> String {
        let outDir: String
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: outPath, isDirectory: &isDirectory), isDirectory.boolValue {
            outDir = outPath
        } else if (outPath as NSString).pathExtension.isEmpty {
            outDir = outPath
        } else {
            outDir = (outPath as NSString).deletingLastPathComponent
        }

        let finalFileName: String
        if let resolveFileName = resolveFileName {
            finalFileName = resolveFileName(peerName, peerModel)
        } else if !(outPath as NSString).lastPathComponent.isEmpty && !(outPath as NSString).pathExtension.isEmpty {
            finalFileName = (outPath as NSString).lastPathComponent
        } else {
            let spaceReplaced = "\(peerName)_\(peerModel)"
                .replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
            let sanitized = spaceReplaced.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
            finalFileName = sanitized.isEmpty ? MinimuxerConstants.defaultRPPairingFileName : "\(sanitized)\(MinimuxerConstants.rpPairingFileSuffix)"
        }
        return outDir.isEmpty ? finalFileName : (outDir as NSString).appendingPathComponent(finalFileName)
    }

    private func syncTriggerWirelessPair(
        targetIp: String,
        targetPort: UInt16,
        hostName: String,
        hostModel: String,
        outPath: String,
        resolveFileName: ((String, String) -> String)?,
        onRequestPin: @escaping (@escaping (String) -> Void) -> Void
    ) throws -> PairedDeviceRecord {
        debugLog("[IdeviceGateway] triggerWirelessPair() called, targetIp: \(targetIp), targetPort: \(targetPort), hostName: \(hostName), hostModel: \(hostModel), outPath: \(outPath)")
        
        let (rpf, identifier) = try generatePairingFile(hostName: hostName)
        defer { rp_pairing_file_free(rpf) }

        guard !targetIp.isEmpty, targetPort > 0 else {
            debugLog("[IdeviceGateway] triggerWirelessPair() failed because target endpoint is invalid: \(targetIp):\(targetPort)")
            throw IdeviceGatewayError(.invalidTargetEndpoint, reason: "Target endpoint IP (\(targetIp)) or port (\(targetPort)) is invalid")
        }

        class PinContext {
            let onRequestPin: (@escaping (String) -> Void) -> Void
            init(_ onRequestPin: @escaping (@escaping (String) -> Void) -> Void) {
                self.onRequestPin = onRequestPin
            }
        }
        let pinContextObj = PinContext(onRequestPin)
        let pinContextPtr = Unmanaged.passRetained(pinContextObj).toOpaque()
        defer { Unmanaged<PinContext>.fromOpaque(pinContextPtr).release() }

        var err: UnsafeMutablePointer<IdeviceFfiError>? = nil
        var peerDevicePtr: UnsafeMutablePointer<RpPairingPeerDeviceC>? = nil

        verboseLog("[IdeviceGateway] triggerWirelessPair() pairing via rppairing_pair_network to \(targetIp):\(targetPort)...")
        try hostName.withCString { hostPtr in
            try withSockaddr(ip: targetIp, port: targetPort) { sockaddrPtr, sockaddrLen in
                err = rppairing_pair_network(
                    sockaddrPtr,
                    sockaddrLen,
                    hostPtr,
                    rpf,
                    { context in
                        guard let context = context else { return nil }
                        let ctxObj = Unmanaged<PinContext>.fromOpaque(context).takeUnretainedValue()
                        let sema = DispatchSemaphore(value: 0)
                        var enteredPin: String? = nil
                        debugLog("[IdeviceGateway] pin_callback invoked, requesting PIN from user UI...")
                        ctxObj.onRequestPin { pin in
                            debugLog("[IdeviceGateway] pin_callback received user entered PIN: '\(pin)'")
                            enteredPin = pin
                            sema.signal()
                        }
                        let waitResult = sema.wait(timeout: .now() + 60.0)
                        if waitResult == .timedOut {
                            debugLog("[IdeviceGateway] pin_callback timed out waiting for user input")
                        }
                        guard let pinStr = enteredPin, let p = strdup(pinStr) else { return nil }
                        return UnsafePointer(p)
                    },
                    pinContextPtr,
                    &peerDevicePtr
                )
            }
        }

        if let err = err {
            let msg = err.pointee.message != nil ? String(cString: err.pointee.message!) : "Pairing failed"
            debugLog("[IdeviceGateway] triggerWirelessPair() pairing failed: \(msg)")
            defer { idevice_error_free(err) }
            throw IdeviceGatewayError(.serviceError, reason: msg)
        }

        var peerName = hostName
        var peerModel = hostModel
        var peerUdid: String? = nil
        var peerAltIrk: [UInt8]? = nil

        if let peer = peerDevicePtr {
            defer { rppairing_peer_device_free(peer) }
            let p = peer.pointee
            if let namePtr = p.name {
                peerName = String(cString: namePtr)
            }
            if let modelPtr = p.model {
                peerModel = String(cString: modelPtr)
            }
            if let udidPtr = p.udid {
                peerUdid = String(cString: udidPtr)
            }
            peerAltIrk = withUnsafeBytes(of: p.alt_irk) { Array($0) }
        }

        let finalOutPath = resolveFinalPairingPath(
            outPath: outPath,
            peerName: peerName,
            peerModel: peerModel,
            resolveFileName: resolveFileName
        )
        verboseLog("[IdeviceGateway] triggerWirelessPair() saving paired device to: \(finalOutPath) (name: '\(peerName)', model: '\(peerModel)')")

        return try finalizeAndSavePairedDevice(
            rpf: rpf,
            hostName: peerName,
            hostModel: peerModel,
            outPath: finalOutPath,
            fallbackUdid: peerUdid ?? identifier,
            initialAltIrk: peerAltIrk
        )
    }

    private func startHouseArrestAfc(bundleId: String) throws -> OpaquePointer {
        debugLog("[IdeviceGateway] startHouseArrestAfc() called, bundleId: \(bundleId)")
        try verifyInitialized()
        
        var afcHandle: OpaquePointer? = nil
        try performWithEitherService(
            connectRP: house_arrest_client_connect_rsd,
            connectLockdown: house_arrest_client_connect,
            cleanup: { _ in }, // no need to free, house_arrest takes ownership of the pointer
            serviceName: "house_arrest"
        ) { client in
            verboseLog("[IdeviceGateway] startHouseArrestAfc() calling house_arrest_vend_container")
            let err = bundleId.withCString { bundleIdPtr in
                house_arrest_vend_container(client, bundleIdPtr, &afcHandle)
            }
            if let err = err {
                let msg = self.getErrorMessage(from: err)
                debugLog("[IdeviceGateway] startHouseArrestAfc() house_arrest_vend_container failed: \(msg)")
                defer { safeFreeError(err) }
                throw IdeviceGatewayError(.serviceError, reason: "Failed to vend container for \(bundleId), error: (\(msg))")
            }
            debugLog("[IdeviceGateway] startHouseArrestAfc() house_arrest_vend_container succeeded")
        }
        
        guard let resultHandle = afcHandle else {
            debugLog("[IdeviceGateway] startHouseArrestAfc() resulting AFC handle is nil")
            throw IdeviceGatewayError(.serviceError, reason: "AFC handle is nil after vend_container")
        }
        return resultHandle
    }

    private func afcListDirectory(client: OpaquePointer, path: String) throws -> [String] {
        verboseLog("[IdeviceGateway] afcListDirectory() called, path: \(path)")
        var entriesRaw: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
        var count: Int = 0
        let err = path.withCString { pathPtr in
            afc_list_directory(client, pathPtr, &entriesRaw, &count)
        }
        if let err = err {
            let msg = self.getErrorMessage(from: err)
            debugLog("[IdeviceGateway] afcListDirectory() afc_list_directory failed for: \(path), error: (\(msg))")
            defer { safeFreeError(err) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to list directory: \(path), error: (\(msg))")
        }
        var items: [String] = []
        if let entries = entriesRaw {
            for i in 0..<count {
                if let cStr = entries[i] {
                    items.append(String(cString: cStr))
                    idevice_string_free(cStr)
                }
            }
            free(entries)
        }
        verboseLog("[IdeviceGateway] afcListDirectory() succeeded, count: \(items.count)")
        return items
    }

    private func afcReadFile(client: OpaquePointer, path: String) throws -> Data {
        debugLog("[IdeviceGateway] afcReadFile() called, path: \(path)")
        var fileHandle: OpaquePointer? = nil
        let openErr = path.withCString { pathPtr in
            afc_file_open(client, pathPtr, AfcFopenMode(rawValue: 1), &fileHandle) // RdOnly mode
        }
        if let openErr = openErr {
            let msg = self.getErrorMessage(from: openErr)
            debugLog("[IdeviceGateway] afcReadFile() afc_file_open failed for: \(path), error: (\(msg))")
            defer { safeFreeError(openErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to open file: \(path), error: (\(msg))")
        }
        defer {
            verboseLog("[IdeviceGateway] afcReadFile() closing file handle")
            _ = afc_file_close(fileHandle)
        }
        
        var dataPtr: UnsafeMutablePointer<UInt8>? = nil
        var length: Int = 0
        let readErr = afc_file_read_entire(fileHandle, &dataPtr, &length)
        if let readErr = readErr {
            let msg = self.getErrorMessage(from: readErr)
            debugLog("[IdeviceGateway] afcReadFile() afc_file_read_entire failed, error: (\(msg))")
            defer { safeFreeError(readErr) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to read file: \(path), error: (\(msg))")
        }
        
        if let ptr = dataPtr {
            let data = Data(bytes: ptr, count: length)
            afc_file_read_data_free(ptr, length)
            debugLog("[IdeviceGateway] afcReadFile() succeeded, read size: \(data.count) bytes")
            return data
        } else {
            debugLog("[IdeviceGateway] afcReadFile() read completed with empty data")
            return Data()
        }
    }

    private func afcGetFileInfo(client: OpaquePointer, path: String) throws -> (isDirectory: Bool, fileSize: Int64) {
        verboseLog("[IdeviceGateway] afcGetFileInfo() called, path: \(path)")
        var info = AfcFileInfo()
        let err = path.withCString { pathPtr in
            afc_get_file_info(client, pathPtr, &info)
        }
        if let err = err {
            debugLog("[IdeviceGateway] afcGetFileInfo() afc_get_file_info failed for: \(path)")
            defer { safeFreeError(err) }
            throw IdeviceGatewayError(.serviceError, reason: "Failed to get info for path: \(path)")
        }
        defer {
            var mutableInfo = info
            afc_file_info_free(&mutableInfo)
        }
        
        let isDirectory = info.st_ifmt != nil && String(cString: info.st_ifmt).contains("S_IFDIR")
        let size = Int64(info.size)
        verboseLog("[IdeviceGateway] afcGetFileInfo() succeeded, isDirectory: \(isDirectory), size: \(size)")
        return (isDirectory, size)
    }

    private func syncAfcListDirectory(bundleId: String, path: String) throws -> [String] {
        let client = try startHouseArrestAfc(bundleId: bundleId)
        defer { afcClientFree(client: client) }
        return try afcListDirectory(client: client, path: path)
    }

    private func syncAfcReadFile(bundleId: String, path: String) throws -> Data {
        let client = try startHouseArrestAfc(bundleId: bundleId)
        defer { afcClientFree(client: client) }
        return try afcReadFile(client: client, path: path)
    }

    private func syncAfcGetFileInfo(bundleId: String, path: String) throws -> (isDirectory: Bool, fileSize: Int64) {
        let client = try startHouseArrestAfc(bundleId: bundleId)
        defer { afcClientFree(client: client) }
        return try afcGetFileInfo(client: client, path: path)
    }

        private func afcRemovePathRecursive(client: OpaquePointer, path: String) throws {
        let (isDirectory, _) = try afcGetFileInfo(client: client, path: path)
        if isDirectory {
            let contents = try afcListDirectory(client: client, path: path)
            for item in contents {
                if item == "." || item == ".." { continue }
                let itemPath = path == "/" ? "/\(item)" : "\(path)/\(item)"
                try afcRemovePathRecursive(client: client, path: itemPath)
            }
        }
        
        let err = path.withCString { pathPtr in
            afc_remove_path(client, pathPtr)
        }
        if let err = err {
            verboseLog("[IdeviceGateway] afcRemovePathRecursive() afc_remove_path failed for: \(path)")
            defer { safeFreeError(err) }
        }
    }

    private func syncWipeContainer(identifier: String) throws {
        debugLog("[IdeviceGateway] wipeContainer() called, identifier: \(identifier)")
        let client = try startHouseArrestAfc(bundleId: identifier)
        defer { afcClientFree(client: client) }
        
        let contents = try afcListDirectory(client: client, path: "/")
        for item in contents {
            if item == "." || item == ".." { continue }
            try afcRemovePathRecursive(client: client, path: "/\(item)")
        }
        debugLog("[IdeviceGateway] wipeContainer() completed, identifier: \(identifier)")
    }

    private func afcClientFree(client: OpaquePointer) {
        debugLog("[IdeviceGateway] afcClientFree() freeing AFC client handle")
        afc_client_free(client)
    }
}

// Async FFI Dispatcher Extensions
extension IdeviceGateway {
    public func start(pairingFileContent: String, preferred: PairingProtocol?) async throws {
        try await ffiDispatcher.perform {
            try self.syncStart(pairingFileContent: pairingFileContent, preferred: preferred)
        }
    }

    public func fetchUDID() async throws -> String {
        try await ffiDispatcher.perform {
            try self.syncFetchUDID()
        }
    }

    public func getLockdownValue(key: String) async throws -> String {
        try await ffiDispatcher.perform {
            try self.syncGetLockdownValue(key: key)
        }
    }

    public func installProvisioningProfile(profile: Data) async throws {
        try await ffiDispatcher.perform {
            try self.syncInstallProvisioningProfile(profile: profile)
        }
    }

    public func removeProvisioningProfile(id: String) async throws {
        try await ffiDispatcher.perform {
            try self.syncRemoveProvisioningProfile(id: id)
        }
    }

    public func removeApp(bundleId: String) async throws {
        try await ffiDispatcher.perform {
            try self.syncRemoveApp(bundleId: bundleId)
        }
    }

    public func sendIpaAfc(bundleId: String, ipaBytes: Data) async throws {
        try await ffiDispatcher.perform {
            try self.syncsendIpaAfc(bundleId: bundleId, ipaBytes: ipaBytes)
        }
    }

    public func sendAppBundleAfc(bundleId: String, appURL: URL) async throws {
        try await ffiDispatcher.perform {
            try self.syncsendAppBundleAfc(bundleId: bundleId, appURL: appURL)
        }
    }

    public func installIpa(bundleId: String) async throws {
        try await ffiDispatcher.perform {
            try self.syncInstallIpa(bundleId: bundleId)
        }
    }

    public func installAppBundle(bundleId: String, appName: String) async throws {
        try await ffiDispatcher.perform {
            try self.syncInstallAppBundle(bundleId: bundleId, appName: appName)
        }
    }

    public func debugApp(appId: String) async throws {
        try await ffiDispatcher.perform {
            try self.syncDebugApp(appId: appId)
        }
    }

    public func debugProcess(pid: UInt32) async throws {
        try await ffiDispatcher.perform {
            try self.syncDebugProcess(pid: pid)
        }
    }

    public func dumpProfiles(docsPath: String) async throws -> String {
        try await ffiDispatcher.perform {
            try self.syncDumpProfiles(docsPath: docsPath)
        }
    }

    public func performHeartbeat(interval: UInt64) async throws -> UInt64 {
        try await ffiDispatcher.perform {
            var newInterval: UInt64 = 0
            try self.syncPerformHeartbeat(interval: interval, newInterval: &newInterval)
            return newInterval > 0 ? newInterval : 1000
        }
    }

    public func mountPersonalizedDdi(image: Data, trustcache: Data, manifest: Data) async throws {
        try await ffiDispatcher.perform {
            try self.syncMountPersonalizedDdi(image: image, trustcache: trustcache, manifest: manifest)
        }
    }

    public func isDDIMounted() async throws -> Bool {
        try await ffiDispatcher.perform {
            try self.syncIsDDIMounted()
        }
    }

    public func mountDeveloperImage(image: Data, signature: Data) async throws {
        try await ffiDispatcher.perform {
            try self.syncMountDeveloperImage(image: image, signature: signature)
        }
    }

    public func startWirelessPair(
        hostName: String,
        hostModel: String,
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)?,
        onReady: @escaping @Sendable (String, UInt16, [String: String]) -> Void,
        onPin: @escaping @Sendable (String) -> Void
    ) async throws -> PairedDeviceRecord {
        try await ffiDispatcher.perform {
            try self.syncStartWirelessPair(
                hostName: hostName,
                hostModel: hostModel,
                outPath: outPath,
                resolveFileName: resolveFileName,
                onReady: onReady,
                onPin: onPin
            )
        }
    }

    public func triggerWirelessPair(
        targetIp: String,
        targetPort: UInt16,
        hostName: String,
        hostModel: String,
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)?,
        onRequestPin: @escaping @Sendable (@escaping @Sendable (String) -> Void) -> Void
    ) async throws -> PairedDeviceRecord {
        try await ffiDispatcher.perform {
            try self.syncTriggerWirelessPair(
                targetIp: targetIp,
                targetPort: targetPort,
                hostName: hostName,
                hostModel: hostModel,
                outPath: outPath,
                resolveFileName: resolveFileName,
                onRequestPin: onRequestPin
            )
        }
    }

    public func afcListDirectory(bundleId: String, path: String) async throws -> [String] {
        try await ffiDispatcher.perform {
            try self.syncAfcListDirectory(bundleId: bundleId, path: path)
        }
    }

    public func afcReadFile(bundleId: String, path: String) async throws -> Data {
        try await ffiDispatcher.perform {
            try self.syncAfcReadFile(bundleId: bundleId, path: path)
        }
    }

    public func afcGetFileInfo(bundleId: String, path: String) async throws -> (isDirectory: Bool, fileSize: Int64) {
        try await ffiDispatcher.perform {
            try self.syncAfcGetFileInfo(bundleId: bundleId, path: path)
        }
    }

    public func wipeContainer(identifier: String) async throws {
        try await ffiDispatcher.perform {
            try self.syncWipeContainer(identifier: identifier)
        }
    }
}
