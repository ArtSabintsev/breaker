// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TorSlim",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "CTorNoLzma",
            targets: ["CTorNoLzma"]
        ),
        .library(
            name: "TorCore",
            targets: ["TorCore"]
        ),
    ],
    targets: [
        .target(
            name: "TorCore",
            path: "Sources/TorCore",
            resources: [
                .process("PrivacyInfo.xcprivacy"),
            ],
            publicHeadersPath: "include"
        ),
        .binaryTarget(
            name: "tor-slim",
            path: "tor-slim.xcframework"
        ),
        .target(
            name: "CTorNoLzma",
            dependencies: ["TorCore", "tor-slim"],
            path: "Sources/CTorNoLzma",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("z"),
            ]
        ),
        .testTarget(
            name: "TorSlimTests",
            dependencies: ["CTorNoLzma", "TorCore"],
            path: "Tests/TorSlimTests"
        ),
    ]
)
