// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FloatingChar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "FloatingCharCore", targets: ["FloatingCharCore"])
    ],
    targets: [
        .target(
            name: "FloatingCharCore"
        ),
        .testTarget(
            name: "FloatingCharCoreTests",
            dependencies: ["FloatingCharCore"]
        )
    ]
)
