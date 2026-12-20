// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "OSDrop",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "OSDrop", targets: ["OSDrop"]),
        .library(name: "OSDropCore", targets: ["OSDropCore"])
    ],
    targets: [
        .target(
            name: "OSDropCore",
            path: "Sources/OSDropCore",
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Network"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "OSDrop",
            dependencies: ["OSDropCore"],
            path: "Sources/OSDrop",
            resources: [
                .process("Resources")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "OSDropCoreTests",
            dependencies: ["OSDropCore"],
            path: "Tests/OSDropCoreTests",
            resources: [.process("Fixtures")]
        ),
        .testTarget(
            name: "OSDropTests",
            dependencies: ["OSDrop", "OSDropCore"],
            path: "Tests/OSDropTests"
        )
    ]
)
