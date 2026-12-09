// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Pitstop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Pitstop",
            path: "Sources/Pitstop",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
