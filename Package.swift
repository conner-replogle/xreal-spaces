// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XrealSpaces",
    platforms: [.macOS(.v15)],
    targets: [
        // Private CoreGraphics virtual-display SPI (CGVirtualDisplay*), header only + shim.
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        // Pure logic: IMU parsing, orientation filter, layout geometry, control protocol.
        .target(name: "XrealSpacesCore", path: "Sources/XrealSpacesCore"),
        .executableTarget(
            name: "XrealSpaces",
            dependencies: ["CVirtualDisplay", "XrealSpacesCore"],
            path: "Sources/XrealSpaces",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon"),
                .linkedFramework("IOKit"),
            ]
        ),
        // Headless anchoring simulator: `swift run -c release xreal-sim --help`.
        .executableTarget(name: "xreal-sim", dependencies: ["XrealSpacesCore"], path: "Sources/xreal-sim"),
        .testTarget(
            name: "XrealSpacesCoreTests",
            dependencies: ["XrealSpacesCore"],
            path: "Tests/XrealSpacesCoreTests"
        ),
    ]
)
