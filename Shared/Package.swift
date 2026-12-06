// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KagaminaCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "KagaminaCore",
            targets: ["KagaminaCore"]
        )
    ],
    targets: [
        .target(
            name: "KagaminaCore",
            path: "Sources/KagaminaCore"
        ),
        .testTarget(
            name: "KagaminaCoreTests",
            dependencies: ["KagaminaCore"],
            path: "Tests/KagaminaCoreTests"
        )
    ]
)
