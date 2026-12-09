// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Portier",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Portier",
            path: "Sources/Portier",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
