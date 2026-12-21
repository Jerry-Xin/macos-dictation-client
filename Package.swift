// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "HeyType",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "DictationApp", targets: ["DictationApp"])],
    targets: [
        .target(name: "DictationContracts"),
        .target(name: "AudioCapture", dependencies: ["DictationContracts"]),
        .target(name: "MacIntegration", dependencies: ["DictationContracts"]),
        .target(name: "GoogleProvider", dependencies: ["DictationContracts"]),
        .target(name: "OpenAIProvider", dependencies: ["DictationContracts"]),
        .target(name: "QwenProvider", dependencies: ["DictationContracts"]),
        .target(name: "AppleProvider", dependencies: ["DictationContracts"]),
        .target(name: "SessionCore", dependencies: ["DictationContracts"]),
        .target(name: "LocalData", dependencies: ["DictationContracts", "HeyTypeCloud"],
                swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        // HeyType account, cloud models and sync. Keep Sources/HeyTypeCloud identical to the iOS repository.
        .target(name: "HeyTypeCloud", dependencies: ["DictationContracts"]),
        .target(name: "AppUI", dependencies: ["DictationContracts", "MacIntegration", "SessionCore", "LocalData", "HeyTypeCloud"],
                swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        .executableTarget(name: "DictationApp", dependencies: [
            "DictationContracts", "AudioCapture", "MacIntegration", "GoogleProvider",
            "OpenAIProvider", "QwenProvider", "AppleProvider", "SessionCore", "LocalData", "AppUI", "HeyTypeCloud",
        ], swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        .testTarget(name: "SessionTests", dependencies: ["DictationContracts", "AudioCapture", "AppleProvider", "SessionCore", "LocalData", "AppUI", "HeyTypeCloud"],
                    swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        .testTarget(name: "ProviderTests", dependencies: ["DictationContracts", "GoogleProvider", "OpenAIProvider", "QwenProvider", "AppleProvider", "SessionCore"]),
        .testTarget(name: "MacIntegrationTests", dependencies: ["DictationContracts", "MacIntegration", "SessionCore"]),
        .testTarget(name: "CloudRoutingTests", dependencies: ["HeyTypeCloud", "DictationContracts", "SessionCore"]),
        .testTarget(name: "HeyTypeCloudTests", dependencies: ["HeyTypeCloud", "DictationContracts", "SessionCore"], exclude: ["Fixtures"]),
        // Runs against a local heytype-api + heytype-admin; skipped unless HEYTYPE_IT_API is set.
        .testTarget(name: "HeyTypeCloudIntegrationTests", dependencies: ["HeyTypeCloud", "DictationContracts", "SessionCore"]),
    ]
)
