// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FujiKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "FujiPTP", targets: ["FujiPTP"]),
        .executable(name: "fuji-cli", targets: ["fuji-cli"]),
        .executable(name: "FujiWirelessMac", targets: ["FujiWirelessMac"]),
        .executable(name: "fuji-unit-test", targets: ["fuji-unit-test"]),
    ],
    targets: [
        .target(name: "FujiPTP"),
        // Run-time bridge to the FUJIFILM Camera Control SDK in Vendor/.
        .target(name: "CFujiXSDK"),
        .target(name: "FujiXSDK", dependencies: ["CFujiXSDK", "FujiPTP"]),
        .executableTarget(
            name: "FujiWirelessMac",
            dependencies: ["FujiPTP", "FujiXSDK"]),
        .executableTarget(
            name: "fuji-unit-test",
            dependencies: ["FujiPTP", "CFujiXSDK", "FujiXSDK"]),
        .executableTarget(
            name: "fuji-cli",
            dependencies: ["FujiPTP", "FujiXSDK"]),
    ]
)
