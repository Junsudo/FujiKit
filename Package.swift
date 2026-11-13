// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FujiKit",
    platforms: [.macOS(.v13), .iOS("26.0")],
    products: [
        .library(name: "FujiPTP", targets: ["FujiPTP"]),
        .library(name: "FujiXSDK", targets: ["FujiXSDK"]),
        .executable(name: "fuji-cli", targets: ["fuji-cli"]),
        .executable(name: "FujiWirelessMac", targets: ["FujiWirelessMac"]),
        .executable(name: "fuji-unit-test", targets: ["fuji-unit-test"]),
    ],
    targets: [
        .target(name: "FujiPTP"),
        // Pictures made from many: timelapse movies, focus stacks, star stacks.
        .target(name: "FujiMake"),
        // Run-time bridge to the FUJIFILM Camera Control SDK in Vendor/.
        .target(name: "CFujiXSDK"),
        .target(name: "FujiXSDK", dependencies: ["CFujiXSDK", "FujiPTP"]),
        .executableTarget(
            name: "FujiWirelessMac",
            dependencies: ["FujiPTP", "FujiXSDK", "FujiMake"]),
        .executableTarget(
            name: "fuji-unit-test",
            dependencies: ["FujiPTP", "CFujiXSDK", "FujiXSDK", "FujiMake"]),
        .executableTarget(
            name: "fuji-cli",
            dependencies: ["FujiPTP", "FujiXSDK"]),
    ]
)
