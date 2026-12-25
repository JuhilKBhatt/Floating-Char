// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FloatingChar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "FloatingCharCore", targets: ["FloatingCharCore"]),
        .library(name: "FloatingCharRenderer", targets: ["FloatingCharRenderer"]),
        .library(name: "FloatingCharMedia", targets: ["FloatingCharMedia"]),
        .library(name: "FloatingCharShell", targets: ["FloatingCharShell"]),
        .executable(name: "FloatingCharApp", targets: ["FloatingCharApp"])
    ],
    targets: [
        .target(
            name: "FloatingCharCore"
        ),
        .target(
            name: "FloatingCharRenderer",
            dependencies: ["FloatingCharCore"],
            resources: [
                .copy("Resources/ASCIIShader.metal"),
                .copy("Resources/anime_open.png"),
                .copy("Resources/anime_closed.png")
            ]
        ),
        .target(
            name: "FloatingCharMedia",
            dependencies: ["FloatingCharCore"]
        ),
        .target(
            name: "FloatingCharShell",
            dependencies: [
                "FloatingCharCore",
                "FloatingCharMedia",
                "FloatingCharRenderer"
            ]
        ),
        .executableTarget(
            name: "FloatingCharApp",
            dependencies: ["FloatingCharMedia", "FloatingCharShell"]
        ),
        .testTarget(
            name: "FloatingCharCoreTests",
            dependencies: ["FloatingCharCore"]
        ),
        .testTarget(
            name: "FloatingCharRendererTests",
            dependencies: ["FloatingCharCore", "FloatingCharRenderer"]
        ),
        .testTarget(
            name: "FloatingCharMediaTests",
            dependencies: ["FloatingCharCore", "FloatingCharMedia", "FloatingCharRenderer"]
        ),
        .testTarget(
            name: "FloatingCharShellTests",
            dependencies: ["FloatingCharCore", "FloatingCharMedia", "FloatingCharRenderer", "FloatingCharShell"]
        )
    ]
)
