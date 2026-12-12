import XCTest
@testable import DeviceGatewayAPI
import MinimuxerCommon

final class GatewayConnectionConfigurationTests: XCTestCase {
    private final class StubGateway: BaseDeviceGateway, @unchecked Sendable {
        private(set) var invalidationCount = 0
        private(set) var invalidationGenerations: [UInt64] = []

        override init() throws {
            try super.init()
        }

        override func invalidateConnection() {
            invalidationCount += 1
        }

        override func invalidateConnection(forConnectionConfigurationGeneration generation: UInt64) {
            invalidationGenerations.append(generation)
            super.invalidateConnection(forConnectionConfigurationGeneration: generation)
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() { lock.withLock { value = true } }
        func get() -> Bool { lock.withLock { value } }
    }

    func testSnapshotContainsOneEndpointPortProxyGeneration() throws {
        let gateway = try StubGateway()
        let proxy = Socks5ProxyConfiguration(
            address: "127.0.0.1",
            port: 49152,
            username: "tsnet",
            password: "runtime-only"
        )

        gateway.setDeviceEndpointIp("100.64.0.12")
        gateway.setPort(49200, for: .rppairing)
        gateway.setSocks5Proxy(proxy)

        let snapshot = gateway.connectionConfigurationSnapshot(for: .rppairing)
        XCTAssertEqual(snapshot.endpointIP, "100.64.0.12")
        XCTAssertEqual(snapshot.port, 49200)
        XCTAssertEqual(snapshot.socks5ProxyConfiguration, proxy)
        XCTAssertTrue(gateway.isCurrentConnectionConfiguration(snapshot))
        XCTAssertEqual(gateway.invalidationCount, 3)
        XCTAssertEqual(gateway.invalidationGenerations, [1, 2, 3])
    }

    func testEndpointChangePreventsStaleSnapshotFromPublishingHandles() throws {
        let gateway = try StubGateway()
        gateway.setDeviceEndpointIp("100.64.0.12")
        let staleSnapshot = gateway.connectionConfigurationSnapshot(for: .rppairing)

        gateway.setDeviceEndpointIp("100.64.0.13")

        var published = false
        let stalePublication: Bool? = gateway.withCurrentConnectionConfiguration(staleSnapshot) {
            published = true
            return true
        }
        XCTAssertNil(stalePublication)
        XCTAssertFalse(published)

        let currentSnapshot = gateway.connectionConfigurationSnapshot(for: .rppairing)
        let currentPublication: Bool? = gateway.withCurrentConnectionConfiguration(currentSnapshot) {
            published = true
            return true
        }
        XCTAssertEqual(currentPublication, true)
        XCTAssertTrue(published)
    }

    func testPortAndProxyChangesInvalidateAnInFlightSnapshot() throws {
        let gateway = try StubGateway()
        let snapshot = gateway.connectionConfigurationSnapshot(for: .rppairing)
        gateway.setPort(49200, for: .rppairing)
        XCTAssertFalse(gateway.isCurrentConnectionConfiguration(snapshot))

        let afterPortChange = gateway.connectionConfigurationSnapshot(for: .rppairing)
        gateway.setSocks5Proxy(Socks5ProxyConfiguration(
            address: "127.0.0.1",
            port: 49152,
            username: "tsnet",
            password: "runtime-only"
        ))
        XCTAssertFalse(gateway.isCurrentConnectionConfiguration(afterPortChange))
    }

    func testConfigurationChangeCannotInterleaveWithHandlePublication() throws {
        let gateway = try StubGateway()
        let snapshot = gateway.connectionConfigurationSnapshot(for: .rppairing)
        let publicationEntered = DispatchSemaphore(value: 0)
        let allowPublicationToFinish = DispatchSemaphore(value: 0)
        let mutationFinished = DispatchSemaphore(value: 0)
        let didPublish = LockedFlag()

        DispatchQueue.global().async {
            _ = gateway.withCurrentConnectionConfiguration(snapshot) {
                publicationEntered.signal()
                _ = allowPublicationToFinish.wait(timeout: .now() + 5)
                didPublish.set()
            }
        }
        XCTAssertEqual(publicationEntered.wait(timeout: .now() + 5), .success)

        DispatchQueue.global().async {
            gateway.setDeviceEndpointIp("100.64.0.99")
            mutationFinished.signal()
        }
        XCTAssertEqual(mutationFinished.wait(timeout: .now()), .timedOut)
        allowPublicationToFinish.signal()
        XCTAssertEqual(mutationFinished.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(didPublish.get())
        XCTAssertFalse(gateway.isCurrentConnectionConfiguration(snapshot))
    }
}
