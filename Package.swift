// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentPulse",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AgentPulse", targets: ["AgentPulse"])
    ],
    targets: [
        .executableTarget(
            name: "AgentPulse",
            path: "Sources/AgentPulse",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "AgentPulseTests",
            dependencies: ["AgentPulse"],
            path: "Tests/AgentPulseTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
