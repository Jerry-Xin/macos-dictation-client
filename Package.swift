// swift-tools-version: 5.10
import Foundation
import PackageDescription

private func staticXCFramework(name: String, localSubpath: String, url: String, checksum: String) -> Target {
    let localPath = ".build/xcframeworks/\(localSubpath)"
    let absolutePath = "\(Context.packageDirectory)/\(localPath)"
    if FileManager.default.fileExists(atPath: absolutePath) {
        return .binaryTarget(name: name, path: localPath)
    }
    return .binaryTarget(name: name, url: url, checksum: checksum)
}

let package = Package(
    name: "HeyType",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "DictationApp", targets: ["DictationApp"])],
    targets: [
        staticXCFramework(
            name: "SherpaOnnxMacOS",
            localSubpath: "SherpaOnnxMacOS/sherpa-onnx.xcframework",
            url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.4-macos-static.xcframework.zip",
            checksum: "6bf091daa974d63f63230b5f444d6439108d068e27d0f394e7465ab349e194b6"
        ),
        staticXCFramework(
            name: "OnnxruntimeMacOS",
            localSubpath: "OnnxruntimeMacOS/onnxruntime.xcframework",
            url: "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-macos-static-xcframework-1.28.2.xcframework.zip",
            checksum: "cb0b0bec912c77229517c463e28a3fac9674c521f9599919efff1ef2b42f3da0"
        ),
        .target(name: "DictationContracts"),
        .target(name: "AudioCapture", dependencies: ["DictationContracts"]),
        .target(name: "MacIntegration", dependencies: ["DictationContracts"]),
        .target(name: "GoogleProvider", dependencies: ["DictationContracts"]),
        .target(name: "OpenAIProvider", dependencies: ["DictationContracts"]),
        .target(name: "QwenProvider", dependencies: ["DictationContracts"]),
        .target(name: "AppleProvider", dependencies: ["DictationContracts"]),
        .target(
            name: "ZipformerProvider",
            dependencies: ["DictationContracts", "AppleProvider", "SherpaOnnxMacOS", "OnnxruntimeMacOS"],
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"),
                .linkedFramework("CoreML"),
                .linkedFramework("Accelerate"),
                .linkedLibrary("c++"),
            ]
        ),
        .target(name: "SessionCore", dependencies: ["DictationContracts"]),
        .target(name: "LocalData", dependencies: ["DictationContracts", "HeyTypeCloud"],
                swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        // HeyType account, cloud models and sync. Keep Sources/HeyTypeCloud identical to the iOS repository.
        .target(name: "HeyTypeCloud", dependencies: ["DictationContracts"]),
        .target(name: "AppUI", dependencies: ["DictationContracts", "MacIntegration", "SessionCore", "LocalData", "HeyTypeCloud"],
                swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        .executableTarget(name: "DictationApp", dependencies: [
            "DictationContracts", "AudioCapture", "MacIntegration", "GoogleProvider",
            "OpenAIProvider", "QwenProvider", "AppleProvider", "ZipformerProvider", "SessionCore", "LocalData", "AppUI", "HeyTypeCloud",
        ], swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        .testTarget(name: "SessionTests", dependencies: ["DictationContracts", "AudioCapture", "AppleProvider", "ZipformerProvider", "SessionCore", "LocalData", "AppUI", "HeyTypeCloud"],
                    swiftSettings: [.define("DEBUG", .when(configuration: .debug))]),
        .testTarget(name: "ProviderTests", dependencies: ["DictationContracts", "GoogleProvider", "OpenAIProvider", "QwenProvider", "AppleProvider", "ZipformerProvider", "SessionCore"]),
        .testTarget(name: "MacIntegrationTests", dependencies: ["DictationContracts", "MacIntegration", "SessionCore"]),
        .testTarget(name: "CloudRoutingTests", dependencies: ["HeyTypeCloud", "DictationContracts", "SessionCore"]),
        .testTarget(name: "HeyTypeCloudTests", dependencies: ["HeyTypeCloud", "DictationContracts", "SessionCore"], exclude: ["Fixtures"]),
        // Runs against a local heytype-api + heytype-admin; skipped unless HEYTYPE_IT_API is set.
        .testTarget(name: "HeyTypeCloudIntegrationTests", dependencies: ["HeyTypeCloud", "DictationContracts", "SessionCore"]),
    ]
)
