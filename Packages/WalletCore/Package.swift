// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "WalletCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "WalletCore",
            targets: ["WalletCore"]
        ),
        .library(
            name: "WalletPriceCore",
            targets: ["WalletPriceCore"]
        ),
    ],
    targets: [
        .target(
            name: "WalletPriceCore",
            path: "Sources/WalletPriceCore",
            swiftSettings: [
                .unsafeFlags(
                    ["-Osize"],
                    .when(configuration: .release)
                ),
            ]
        ),
        .target(
            name: "WalletCore",
            dependencies: ["WalletPriceCore"],
            path: "Sources/WalletCore",
            swiftSettings: [
                .unsafeFlags(
                    ["-Osize", "-Xfrontend", "-internalize-at-link"],
                    .when(configuration: .release)
                ),
            ]
        ),
        .testTarget(
            name: "WalletCoreTests",
            dependencies: ["WalletCore"],
            path: "Tests/WalletCoreTests"
        ),
    ]
)
