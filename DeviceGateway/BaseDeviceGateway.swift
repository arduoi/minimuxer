//
//  BaseDeviceGateway.swift
//  Minimuxer
//
//  Created by Magesh K on 05/09/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import MinimuxerCommon

enum AbstractClassError: Error, Sendable {
    case abstractInitializerInvoked
    case abstractMethodInvoked
}

open class BaseDeviceGateway: @unchecked Sendable {
    public package(set) var pairingFileType: PairingProtocol = .unknown
    public package(set) var pairingDataDict: [String: any Sendable]? = nil

    public package(set) var pairingFileData: Data? = nil {
        didSet {
            guard let pairingFileData else {
                self.pairingDataDict = nil
                return
            }
            self.pairingDataDict = try? PropertyListSerialization.propertyList(
                from: pairingFileData,
                options: [],
                format: nil
            ) as? [String: any Sendable]
        }
    }

    private struct ConnectionConfigurationState {
        var endpointIP: String?
        var socks5ProxyConfiguration: Socks5ProxyConfiguration?
        var protocolPorts: [PairingProtocol: UInt16] = [:]
        var generation: UInt64 = 0
    }

    private let connectionConfigurationLock = NSLock()
    private var connectionConfiguration = ConnectionConfigurationState(endpointIP: nil, socks5ProxyConfiguration: nil)

    public package(set) var deviceEndpointIp: String? {
        get { connectionConfigurationLock.withLock { connectionConfiguration.endpointIP } }
        set { setDeviceEndpointIp(newValue) }
    }

    public package(set) var socks5ProxyConfiguration: Socks5ProxyConfiguration? {
        get { connectionConfigurationLock.withLock { connectionConfiguration.socks5ProxyConfiguration } }
        set { setSocks5Proxy(newValue) }
    }

    public package(set) var isInitialized: Bool = false

    public init() throws {
        if Self.self === BaseDeviceGateway.self {
            throw AbstractClassError.abstractInitializerInvoked
        }
    }

    public func setPairingFileData(_ data: Data?) {
        self.pairingFileData = data
    }

    public func setPairingFileType(_ type: PairingProtocol) {
        self.pairingFileType = type
    }

    public func setInitialized(_ initialized: Bool) {
        self.isInitialized = initialized
    }

    public func getPort(for protocolType: PairingProtocol) -> UInt16 {
        connectionConfigurationLock.withLock {
            connectionConfiguration.protocolPorts[protocolType] ?? protocolType.defaultPort
        }
    }

    package func connectionConfigurationSnapshot(
        for protocolType: PairingProtocol
    ) -> GatewayConnectionConfigurationSnapshot {
        connectionConfigurationLock.withLock {
            GatewayConnectionConfigurationSnapshot(
                endpointIP: connectionConfiguration.endpointIP,
                port: connectionConfiguration.protocolPorts[protocolType] ?? protocolType.defaultPort,
                socks5ProxyConfiguration: connectionConfiguration.socks5ProxyConfiguration,
                generation: connectionConfiguration.generation
            )
        }
    }

    package func isCurrentConnectionConfiguration(
        _ snapshot: GatewayConnectionConfigurationSnapshot
    ) -> Bool {
        connectionConfigurationLock.withLock {
            connectionConfiguration.generation == snapshot.generation
        }
    }

    /// Publishes resources only while their source configuration is still current.
    /// The lock is shared with every connection-configuration setter, making the
    /// generation check and publication one atomic step.
    @discardableResult
    package func withCurrentConnectionConfiguration<T>(
        _ snapshot: GatewayConnectionConfigurationSnapshot,
        _ publish: () throws -> T
    ) rethrows -> T? {
        try connectionConfigurationLock.withLock {
            guard connectionConfiguration.generation == snapshot.generation else { return nil }
            return try publish()
        }
    }

    private var logTag: String {
        String(describing: type(of: self))
    }

    public func setPort(_ port: UInt16, for protocolType: PairingProtocol) {
        let changedGeneration = connectionConfigurationLock.withLock { () -> UInt64? in
            let currentPort = connectionConfiguration.protocolPorts[protocolType] ?? protocolType.defaultPort
            guard currentPort != port else { return nil }
            connectionConfiguration.protocolPorts[protocolType] = port
            connectionConfiguration.generation &+= 1
            return connectionConfiguration.generation
        }
        guard let changedGeneration else { return }
        debugLog("[\(logTag)] setPort(\(port), for: .\(protocolType)) called")
        invalidateConnection(forConnectionConfigurationGeneration: changedGeneration)
    }

    public func setDeviceEndpointIp(_ ip: String?) {
        let changedGeneration = connectionConfigurationLock.withLock { () -> UInt64? in
            guard connectionConfiguration.endpointIP != ip else { return nil }
            connectionConfiguration.endpointIP = ip
            connectionConfiguration.generation &+= 1
            return connectionConfiguration.generation
        }
        guard let changedGeneration else {
            debugLog("[\(logTag)] setDeviceEndpointIp: IP is already \(ip ?? "nil"), skipping invalidation")
            return
        }
        debugLog("[\(logTag)] setDeviceEndpointIp(\(ip ?? "nil")) called")
        invalidateConnection(forConnectionConfigurationGeneration: changedGeneration)
    }

    public func setSocks5Proxy(_ configuration: Socks5ProxyConfiguration?) {
        let changedGeneration = connectionConfigurationLock.withLock { () -> UInt64? in
            guard connectionConfiguration.socks5ProxyConfiguration != configuration else { return nil }
            connectionConfiguration.socks5ProxyConfiguration = configuration
            connectionConfiguration.generation &+= 1
            return connectionConfiguration.generation
        }
        guard let changedGeneration else { return }
        invalidateConnection(forConnectionConfigurationGeneration: changedGeneration)
    }

    open func testDeviceConnection(ip: String, port: UInt16, timeoutMs: Int) -> Bool {
        NetworkUtils.testTCP(ip: ip, port: port, timeoutMs: timeoutMs)
    }

    open func setLogging(_ enabled: Bool) {
        DeviceGatewayLogging.setLogging(enabled)
        debugLog("[\(logTag)] setLogging(\(enabled)) called")
    }

    open func invalidateConnection() {
        // Subclasses override to invalidate cached handles/tunnels
    }

    /// Connection-setting changes can invalidate handles from older snapshots.
    /// The default preserves the legacy invalidation hook for other backends.
    open func invalidateConnection(forConnectionConfigurationGeneration generation: UInt64) {
        invalidateConnection()
    }

    open func cleanup() {
        setInitialized(false)
        setPairingFileData(nil)
        setPairingFileType(.unknown)
        invalidateConnection()
    }

    open func stop() async throws {
        cleanup()
    }
}


public struct RSPStopReply: Codable, Sendable {
    public let rawPacket: String
    public let signal: UInt8?
    public let threadId: String?
    public let registers: [String: String]
    public let metadata: [String: String]

    public init?(rawPacket: String) {
        guard rawPacket.hasPrefix("T") else { return nil }
        self.rawPacket = rawPacket

        let hexSig = rawPacket.dropFirst().prefix(2)
        self.signal = UInt8(hexSig, radix: 16)

        var parsedThreadId: String?
        var parsedRegs: [String: String] = [:]
        var parsedMeta: [String: String] = [:]

        let body = rawPacket.dropFirst(1 + hexSig.count)
        let pairs = body.split(separator: ";")
        for pair in pairs {
            let parts = pair.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let val = String(parts[1])

            if key == "thread" {
                parsedThreadId = val
            } else if key.allSatisfy({ $0.isHexDigit }) || ["pc", "sp", "fp", "lr", "cpsr"].contains(key) {
                parsedRegs[key] = val
            } else {
                parsedMeta[key] = val
            }
        }

        self.threadId = parsedThreadId
        self.registers = parsedRegs
        self.metadata = parsedMeta
    }

    public var jsonPrettyPrinted: String? {
        guard let data = try? JSONEncoder().encode(self),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: prettyData, encoding: .utf8)
    }
}

public struct RSPProcessInfo: Sendable, Equatable, Hashable {
    public let pid: UInt32
    public let name: String
    public let executable: String

    public init?(rawResponse: String) {
        guard !rawResponse.isEmpty, !rawResponse.hasPrefix("E") else { return nil }

        var parsedPid: UInt32?
        var parsedName = ""
        var parsedExecutable = ""

        let pairs = rawResponse.split(separator: ";")
        for pair in pairs {
            let parts = pair.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = String(parts[1]).trimmingCharacters(in: .whitespaces)

            switch key {
            case "pid":
                parsedPid = UInt32(val, radix: 16) ?? UInt32(val)
            case "name":
                parsedName = BaseDeviceGateway.decodeHexASCII(val) ?? val
            case "executable":
                parsedExecutable = BaseDeviceGateway.decodeHexASCII(val) ?? val
            default:
                break
            }
        }

        guard let pid = parsedPid else { return nil }
        self.pid = pid
        self.name = parsedName
        self.executable = parsedExecutable
    }

    public func matches(term: String) -> Bool {
        name.localizedCaseInsensitiveContains(term) ||
        (!executable.isEmpty && executable.localizedCaseInsensitiveContains(term))
    }
}

extension BaseDeviceGateway { 

    public static func stringToHex(_ str: String) -> String {
        str.utf8.map { String(format: "%02x", $0) }.joined()
    }

    public static func decodeHexASCII(_ hex: String) -> String? {
        let utf8 = hex.utf8
        guard utf8.count % 2 == 0 else { return nil }
        var data = Data(capacity: utf8.count / 2)
        var byte: UInt8 = 0

        for (index, char) in utf8.enumerated() {
            let val: UInt8
            switch char {
            case 48...57:  val = char - 48       // '0'...'9'
            case 65...70:  val = char - 65 + 10  // 'A'...'F'
            case 97...102: val = char - 97 + 10  // 'a'...'f'
            default: return nil
            }

            if index.isMultiple(of: 2) {
                byte = val << 4
            } else {
                data.append(byte | val)
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii)
    }

    open func findProcessPID(
        appId: String,
        bundlePath: String? = nil,
        executableName: String? = nil,
        sendCommand: (String, [String]) throws -> String?
    ) throws -> UInt32? {
        debugLog("[\(logTag)] findProcessPID() searching for appId: \(appId), bundlePath: \(bundlePath ?? "nil"), executableName: \(executableName ?? "nil")")

        var targetTerms: [String] = []

        if let executableName, !executableName.isEmpty {
            targetTerms.append(executableName)
        }

        if let bundlePath, !bundlePath.isEmpty {
            let lastComponent = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
            if !lastComponent.isEmpty && lastComponent != "App" && !targetTerms.contains(lastComponent) {
                targetTerms.append(lastComponent)
            }
        }

        let components = appId.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" })
        for comp in components {
            let str = String(comp)
            if ["com", "org", "net", "io", "app", "ios"].contains(str.lowercased()) { continue }
            if str.count == 10 && str.allSatisfy({ $0.isLetter || $0.isNumber }) && str.uppercased() == str {
                continue
            }
            let stripped = str.trimmingCharacters(in: .decimalDigits)
            if !stripped.isEmpty && stripped != str && !targetTerms.contains(stripped) {
                targetTerms.append(stripped)
            }
            if !targetTerms.contains(str) {
                targetTerms.append(str)
            }
        }

        let dotComponents = appId.split(separator: ".")
        if dotComponents.count > 1 {
            let withoutSuffix = dotComponents.dropLast().joined(separator: ".")
            if !withoutSuffix.isEmpty && !targetTerms.contains(withoutSuffix) {
                targetTerms.append(withoutSuffix)
            }
        }

        if !targetTerms.contains(appId) {
            targetTerms.append(appId)
        }

        verboseLog("[\(logTag)] findProcessPID() target search terms: \(targetTerms)")

        // Direct attach via RSP vAttachName
        for term in targetTerms {
            let hex = Self.stringToHex(term)
            let attachCmd = "vAttachName;\(hex)"
            debugLog("[\(logTag)] findProcessPID() trying direct attach: '\(attachCmd)' for term '\(term)'")

            guard let attachResp = try? sendCommand(attachCmd, []),
                  !attachResp.isEmpty,
                  !attachResp.hasPrefix("E")
            else {
                continue
            }

            debugLog("[\(logTag)] findProcessPID() direct attach succeeded: '\(attachResp)'")
            if let stopReply = RSPStopReply(rawPacket: attachResp), let json = stopReply.jsonPrettyPrinted {
                debugLog("[\(logTag)] direct attach stop reply JSON:\n\(json)")
            }
            _ = try? sendCommand("D", [])
            return 0
        }

        debugLog("[\(logTag)] findProcessPID() no running process found for \(appId)")
        return nil
    }
}
