// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Pidstop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Pidstop",
            path: "Sources/Pidstop",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
