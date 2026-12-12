import Foundation
import Security
@testable import LocalData
import XCTest

final class KeychainScopeTests: XCTestCase {
    // All inputs must be rejected before invoking any Keychain API.
    func testServiceRejectsUnknownAccountsAndOperations() {
        for operation in ["read", "save", "exists", "remove"] {
            let reply = ProviderKeychain.perform(operation, account: "unknown", value: Data([1]))
            XCTAssertEqual(reply.0, errSecParam)
            XCTAssertNil(reply.1)
        }
        XCTAssertEqual(ProviderKeychain.perform("list", account: "google", value: nil).0, errSecParam)
    }

    func testServiceRejectsEmptyAndOversizedWrites() {
        for data in [nil, Data(), Data(repeating: 1, count: 1025)] {
            XCTAssertEqual(ProviderKeychain.perform("save", account: "openai", value: data).0, errSecParam)
        }
    }
}
