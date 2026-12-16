import CryptoKit
import DictationContracts
import Foundation
@testable import LocalData
import XCTest

final class CredentialVaultTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directory: URL { root.appendingPathComponent("Credentials") }
    private var google: URL { directory.appendingPathComponent("google.vdc") }
    private var openAI: URL { directory.appendingPathComponent("openai.vdc") }
    private let fixture = "fictional-test-key-9$!+&/=?"
    // Substitute only the hardware boundary. Exercise the real KDF, GCM and file operations.
    private let device: DeviceAgreement = {
        let privateKey = P256.KeyAgreement.PrivateKey()
        return DeviceAgreement { previous, peer in
            let tag = Data("test-device".utf8)
            guard previous == nil || previous == tag else { throw CredentialError.damaged }
            return (tag, try privateKey.sharedSecretFromKeyAgreement(with: peer))
        }
    }()
    private var vault: CredentialVault { CredentialVault(directory: directory, device: device) }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func reject<T>(_ expected: CredentialError, _ operation: () throws -> T,
                           file: StaticString = #filePath, line: UInt = #line) {
        do {
            _ = try operation()
            XCTFail("Expected a credential error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CredentialError, expected, file: file, line: line)
        }
    }

    func testNoRecordCreatesNoFilesAndNeverInvokesHardware() throws {
        let store = CredentialVault(directory: directory, device: DeviceAgreement { _, _ in
            XCTFail("Unexpected hardware call")
            throw CredentialError.unavailable
        })
        XCTAssertFalse(store.contains(.google))
        XCTAssertNil(try store.load(.openAI))
        try store.remove(.google)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testInvalidOrOversizedKeysCannotOverwriteExistingRecord() throws {
        try vault.save(fixture, for: .google)
        let previous = try Data(contentsOf: google)
        for invalid in ["", "   ", "foo bar", "foo\nbar", String(repeating: "测", count: 342)] {
            reject(.invalid) { try vault.save(invalid, for: .google) }
        }
        XCTAssertEqual(try Data(contentsOf: google), previous)
        XCTAssertEqual(try vault.load(.google), fixture)
        let maximum = String(repeating: "a", count: 1024)
        try vault.save(maximum, for: .google)
        XCTAssertEqual(try vault.load(.google), maximum)
    }

    @MainActor func testSettingsPersistProvidersIndependentlyOutsideDefaults() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = LocalSettings(defaults: defaults, credentialsDirectory: directory, device: device)
        try store.saveKey("  \(fixture)\n", for: .google)
        try store.saveKey("other-fixture", for: .openAI)
        try store.saveKey("qwen-fixture", for: .qwen)
        XCTAssertTrue(defaults.persistentDomain(forName: domain)?.isEmpty ?? true)
        let reopened = LocalSettings(defaults: defaults, credentialsDirectory: directory, device: device)
        XCTAssertEqual(try reopened.loadKey(.google), fixture)
        XCTAssertEqual(try reopened.loadKey(.openAI), "other-fixture")
        XCTAssertEqual(try reopened.loadKey(.qwen), "qwen-fixture")
        try reopened.removeKey(.qwen)
        XCTAssertNil(try store.loadKey(.qwen))
        try reopened.removeKey(.google)
        try reopened.removeKey(.google)
        XCTAssertFalse(store.hasKey(.google))
        XCTAssertNil(try store.loadKey(.google))
        XCTAssertTrue(store.hasKey(.openAI))
        XCTAssertEqual(try store.loadKey(.openAI), "other-fixture")
    }

    func testCiphertextIsRandomizedAndFilesArePrivate() throws {
        try vault.save(fixture, for: .google)
        let first = try Data(contentsOf: google)
        try vault.save(fixture, for: .google)
        let second = try Data(contentsOf: google)
        XCTAssertFalse(first == second)
        XCTAssertNil(second.range(of: Data(fixture.utf8)))
        XCTAssertNil(second.range(of: Data(fixture.utf8).base64EncodedData()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["google.vdc"])
        for (url, mode) in [(directory, 0o700), (google, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, mode)
        }
    }

    func testSwappedProviderAndWrongDeviceAreRejected() throws {
        try vault.save(fixture, for: .google)
        try FileManager.default.copyItem(at: google, to: openAI)
        reject(.damaged) { try vault.load(.openAI) }
        let other = P256.KeyAgreement.PrivateKey()
        let otherVault = CredentialVault(directory: directory, device: DeviceAgreement { tag, peer in
            (try XCTUnwrap(tag), try other.sharedSecretFromKeyAgreement(with: peer))
        })
        reject(.damaged) { try otherVault.load(.google) }
        XCTAssertEqual(try vault.load(.google), fixture)
    }

    func testAlteredRecordVersionDeviceKeyPeerAndGCMTagFailClosed() throws {
        try vault.save(fixture, for: .google)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: google)) as? [String: Any])
        for field in ["version", "deviceKey", "peer", "sealed"] {
            var edited = original
            if field == "version" { edited[field] = 2 }
            else {
                var bytes = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(edited[field] as? String)))
                bytes[bytes.count - 1] ^= 1
                edited[field] = bytes.base64EncodedString()
            }
            try JSONSerialization.data(withJSONObject: edited).write(to: google)
            reject(.damaged) { try vault.load(.google) }
        }
    }

    func testCorruptFilesCanBeReplacedOrRemovedWithoutDecrypting() throws {
        try vault.save(fixture, for: .google)
        for data in [Data(), Data("bad".utf8), Data(repeating: 1, count: 16_385)] {
            try data.write(to: google)
            reject(.damaged) { try vault.load(.google) }
            XCTAssertTrue(vault.contains(.google))
        }
        try vault.save("repaired", for: .google)
        XCTAssertEqual(try vault.load(.google), "repaired")
        try Data().write(to: google)
        try vault.remove(.google)
        XCTAssertFalse(vault.contains(.google))
    }

    func testUnavailableHardwareNeverFallsBackOrOverwrites() throws {
        try vault.save(fixture, for: .google)
        let blocked = CredentialVault(directory: directory, device: DeviceAgreement { _, _ in
            throw CredentialError.unavailable
        })
        XCTAssertTrue(blocked.contains(.google))
        reject(.unavailable) { try blocked.load(.google) }
        reject(.unavailable) { try blocked.save("new", for: .google) }
        reject(.unavailable) { try blocked.save("new", for: .openAI) }
        XCTAssertFalse(blocked.contains(.openAI))
        XCTAssertEqual(try vault.load(.google), fixture)
    }

    func testSymlinksAndSharedPermissionsAreRejected() throws {
        try vault.save(fixture, for: .google)
        let manager = FileManager.default
        try manager.createSymbolicLink(at: openAI, withDestinationURL: google)
        reject(.storage) { try vault.load(.openAI) }
        reject(.storage) { try vault.save("new", for: .openAI) }
        reject(.storage) { try vault.remove(.openAI) }
        let alias = root.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: directory)
        let redirected = CredentialVault(directory: alias, device: device)
        reject(.storage) { try redirected.save("new", for: .google) }
        XCTAssertEqual(try vault.load(.google), fixture)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: google.path)
        reject(.storage) { try vault.load(.google) }
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        reject(.storage) { try vault.save("new", for: .google) }
    }
}
