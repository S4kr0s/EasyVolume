// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EasyVolume",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/S4kr0s/EasyKit.git", from: "1.0.0")
    ],
    targets: [
        .executableTarget(
            name: "EasyVolume",
            dependencies: [
                .product(name: "EasyKit", package: "EasyKit"),
                .product(name: "EasyUpdater", package: "EasyKit"),
            ],
            path: "Sources/VolumeMixer",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "EasyVolumeTests",
            dependencies: ["EasyVolume", .product(name: "EasyKit", package: "EasyKit")],
            path: "Tests/EasyVolumeTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
