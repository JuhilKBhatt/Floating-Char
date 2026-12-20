// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FloatingChar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "FloatingCharCore", targets: ["FloatingCharCore"]),
        .library(name: "FloatingCharRenderer", targets: ["FloatingCharRenderer"])
    ],
    targets: [
        .target(
            name: "FloatingCharCore"
        ),
        .target(
            name: "FloatingCharRenderer",
            dependencies: ["FloatingCharCore"],
            resources: [
                .copy("Resources/ASCIIShader.metal")
            ]
        ),
        .testTarget(
            name: "FloatingCharCoreTests",
            dependencies: ["FloatingCharCore"]
        ),
        .testTarget(
            name: "FloatingCharRendererTests",
            dependencies: ["FloatingCharCore", "FloatingCharRenderer"]
        )
    ]
)
