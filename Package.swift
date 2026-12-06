// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OSXMB",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "OSXMB", targets: ["OSXMB"])
    ],
    targets: [
        .executableTarget(
            name: "OSXMB",
            path: "Sources/OSXMB",
            resources: [
                .copy("Resources"),
                .copy("Shaders/XMBShaders.metal")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
