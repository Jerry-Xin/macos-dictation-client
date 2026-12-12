import CryptoKit
import DictationContracts
import Foundation
@testable import LocalData

// Every invocation starts in a fresh process. Only a synthetic UUID and a
// directory inside the temporary build are shared between launches.
@main enum Probe {
    @MainActor static func main() {
        guard CommandLine.arguments.count == 4,
              let id = UUID(uuidString: CommandLine.arguments[3]),
              SecureEnclave.isAvailable else {
            print("FAIL invalid arguments or Secure Enclave unavailable")
            exit(1)
        }
        let operation = CommandLine.arguments[1]
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let google = "fixture-google-" + id.uuidString
        let openAI = "fixture-openai-" + id.uuidString
        let rotated = "fixture-replacement-" + id.uuidString
        let store = LocalSettings(defaults: .standard, credentialsDirectory: directory)

        @MainActor func expect(_ provider: ProviderID, _ key: String?) throws {
            guard store.hasKey(provider) == (key != nil), try store.loadKey(provider) == key else {
                print("FAIL unexpected credential state for \(provider.rawValue) during \(operation)")
                exit(1)
            }
        }

        do {
            #if WRITER
            switch operation {
            case "write":
                try expect(.google, nil)
                try expect(.openAI, nil)
                try store.saveKey(google, for: .google)
                try store.saveKey(openAI, for: .openAI)
            case "restart":
                try expect(.google, google)
                try expect(.openAI, openAI)
            default: exit(1)
            }
            #else
            switch operation {
            case "upgrade":
                try expect(.google, google)
                try expect(.openAI, openAI)
                try store.saveKey(rotated, for: .google)
            case "remove":
                try expect(.google, rotated)
                try expect(.openAI, openAI)
                try store.removeKey(.google)
                try expect(.google, nil)
                try expect(.openAI, openAI)
                try store.removeKey(.openAI)
            case "verify-deletion":
                try expect(.google, nil)
                try expect(.openAI, nil)
            default: exit(1)
            }
            #endif
            if operation == "write" || operation == "upgrade" {
                try verifyFiles(directory, fixtures: [google, openAI, rotated])
            }
            print("PASS \(operation)")
        } catch {
            print("FAIL \(operation) with \(type(of: error))")
            exit(1)
        }
    }

    static func verifyFiles(_ directory: URL, fixtures: [String]) throws {
        let manager = FileManager.default
        var checked = 0
        for path in try manager.subpathsOfDirectory(atPath: directory.path) {
            let url = directory.appendingPathComponent(path)
            let attributes = try manager.attributesOfItem(atPath: url.path)
            if attributes[.type] as? FileAttributeType == .typeDirectory { continue }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let mode = attributes[.posixPermissions] as? NSNumber,
                  mode.uint16Value & 0o077 == 0 else {
                print("FAIL credential file type or permissions")
                exit(1)
            }
            let record = try Data(contentsOf: url)
            for fixture in fixtures {
                let bytes = Data(fixture.utf8)
                guard !path.contains(fixture), record.range(of: bytes) == nil,
                      record.range(of: bytes.base64EncodedData()) == nil else {
                    print("FAIL unencrypted fixture on disk")
                    exit(1)
                }
            }
            checked += 1
        }
        guard checked > 0 else {
            print("FAIL no credential files found")
            exit(1)
        }
    }
}
