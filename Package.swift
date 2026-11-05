// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FujiKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "FujiKit", targets: ["FujiKit"]),
        .library(name: "FujiPTP", targets: ["FujiPTP"]),
        .executable(name: "fuji-cli", targets: ["fuji-cli"]),
        .executable(name: "FujiWirelessMac", targets: ["FujiWirelessMac"]),
        .executable(name: "fuji-mock-test", targets: ["fuji-mock-test"]),
        .executable(name: "fuji-unit-test", targets: ["fuji-unit-test"]),
    ],
    targets: [
        .target(name: "FujiKit"),
        .target(name: "FujiPTP"),
        // Run-time bridge to the FUJIFILM Camera Control SDK. The SDK itself is
        // not in the repository; it is dlopen'ed from a user-supplied folder.
        .target(name: "CFujiXSDK"),
        .target(name: "FujiXSDK", dependencies: ["CFujiXSDK", "FujiPTP"]),
        .systemLibrary(
            name: "CLibUSB",
            pkgConfig: nil,
            providers: [.brew(["libusb"])]),
        .target(
            name: "FujiUSBRaw",
            dependencies: ["CLibUSB", "FujiPTP"],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/opt/libusb/lib"]),
            ]),
        .executableTarget(
            name: "FujiWirelessMac",
            dependencies: ["FujiKit", "FujiPTP", "FujiXSDK"]),
        .executableTarget(
            name: "fuji-mock-test",
            dependencies: ["FujiPTP"]),
        .executableTarget(
            name: "fuji-unit-test",
            dependencies: ["FujiPTP", "CFujiXSDK"]),
        .executableTarget(
            name: "fuji-cli",
            dependencies: ["FujiKit", "FujiPTP", "FujiUSBRaw", "FujiXSDK"],
            // macOS TCC reads NSBluetoothAlwaysUsageDescription from the
            // binary's __TEXT/__info_plist section when there is no bundle.
            // Without it the process is killed before CoreBluetooth even starts.
            cSettings: [
                .headerSearchPath("../CLibUSB"),
                .unsafeFlags(["-I/opt/homebrew/opt/libusb/include/libusb-1.0"]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/fuji-cli/Support/Info.plist",
                    "-L/opt/homebrew/opt/libusb/lib",
                ]),
            ]),
    ]
)
