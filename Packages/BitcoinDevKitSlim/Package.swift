// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BitcoinDevKitSlim",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "BitcoinDevKit",
            targets: ["BitcoinDevKit"]
        ),
    ],
    dependencies: [
        .package(path: "../WalletCore"),
    ],
    targets: [
        .binaryTarget(
            name: "bdkFFI",
            path: "bdkFFI.xcframework"
        ),
        .target(
            name: "BitcoinDevKit",
            dependencies: ["bdkFFI"],
            path: "Sources/BitcoinDevKit",
            swiftSettings: [
                .unsafeFlags(
                    ["-Osize", "-Xfrontend", "-internalize-at-link"],
                    .when(configuration: .release)
                ),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Security"),
            ]
        ),
        .testTarget(
            name: "BDKWalletCoreTests",
            dependencies: [
                "BitcoinDevKit",
                .product(name: "WalletCore", package: "WalletCore"),
            ],
            path: "Tests/BDKWalletCoreTests"
        ),
    ]
)
