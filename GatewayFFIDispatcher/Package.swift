// swift-tools-version: 5.9
import PackageDescription

// This is the production dispatcher consumed by DeviceGateway. Its isolated test
// target stays independent of DeviceGateway's Apple-only binary dependencies.
let package = Package(
    name: "GatewayFFIDispatcher",
    products: [
        .library(
            name: "GatewayFFIDispatcher",
            targets: ["GatewayFFIDispatcher"]
        )
    ],
    targets: [
        .target(name: "GatewayFFIDispatcher"),
        .testTarget(
            name: "GatewayFFIDispatcherTests",
            dependencies: ["GatewayFFIDispatcher"]
        )
    ]
)
