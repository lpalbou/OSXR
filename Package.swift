// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "xr-os",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(
            name: "xr-os",
            targets: ["XROSApp"]
        ),
    ],
    targets: [
        .target(
            name: "XRVirtualDisplayBridge",
            path: "Sources/XRVirtualDisplayBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Foundation"),
            ]
        ),
        .executableTarget(
            name: "XROSApp",
            dependencies: ["XRVirtualDisplayBridge"],
            path: "Sources/XROSApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("Network"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
    ]
)
