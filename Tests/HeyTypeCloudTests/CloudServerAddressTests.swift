import Foundation
import XCTest
@testable import HeyTypeCloud

/// Hidden server panel: address normalization, source priority and the /healthz probe.
final class CloudServerAddressTests: XCTestCase {
    private let builtIn = URL(string: "https://api.example.invalid")!

    func testNormalizeAcceptsHttpAndBareHosts() {
        XCTAssertEqual(CloudServerAddress.normalize(" https://api.example.test/ ")?.absoluteString, "https://api.example.test")
        XCTAssertEqual(CloudServerAddress.normalize("HTTP://127.0.0.1:8080")?.absoluteString, "http://127.0.0.1:8080")
        XCTAssertEqual(CloudServerAddress.normalize("203.0.113.5")?.absoluteString, "https://203.0.113.5")
        XCTAssertEqual(CloudServerAddress.normalize("203.0.113.5:8443")?.absoluteString, "https://203.0.113.5:8443")
        XCTAssertEqual(CloudServerAddress.normalize("api.example.test/prefix/")?.absoluteString, "https://api.example.test/prefix")
    }

    func testNormalizeRejectsUnsafeOrIncompleteValues() {
        for bad in [nil, "", "   ", "ftp://203.0.113.5", "javascript:alert(1)", "http://", "https://a.test?x=1",
                    "https://a.test#f", "https://user:pw@a.test", "https://a.test:70000", "not a url"] {
            XCTAssertNil(CloudServerAddress.normalize(bad), String(describing: bad))
        }
    }

    func testResolvePriorityOverrideThenBundledThenBuiltIn() {
        XCTAssertEqual(CloudServerAddress.resolve(override: "https://custom.test", bundled: "203.0.113.5", builtIn: builtIn),
                       CloudServerAddress(url: URL(string: "https://custom.test")!, source: .custom))
        XCTAssertEqual(CloudServerAddress.resolve(override: nil, bundled: "203.0.113.5", builtIn: builtIn),
                       CloudServerAddress(url: URL(string: "https://203.0.113.5")!, source: .bundled))
        XCTAssertEqual(CloudServerAddress.resolve(override: "ftp://x", bundled: "bad value", builtIn: builtIn),
                       CloudServerAddress(url: builtIn, source: .builtIn))
        XCTAssertNil(CloudServerAddress.resolve(override: "", bundled: nil, builtIn: nil))
    }

    func testBundledValueIgnoresEmptyAndUnexpandedBuildSettings() {
        XCTAssertNil(CloudServerAddress.bundledValue(nil))
        XCTAssertNil(CloudServerAddress.bundledValue([CloudServerAddress.infoPlistKey: "  "]))
        XCTAssertNil(CloudServerAddress.bundledValue([CloudServerAddress.infoPlistKey: "$(HEYTYPE_SERVER_URL)"]))
        XCTAssertEqual(CloudServerAddress.bundledValue([CloudServerAddress.infoPlistKey: " 203.0.113.5 "]), "203.0.113.5")
    }

    func testProbeRequiresHealthz200() async throws {
        StubProtocol.install { request, _ in
            XCTAssertEqual(request.url?.absoluteString, "https://api.example.test/healthz")
            return .init(status: 200, json: ["status": "ok"])
        }
        try await CloudServerProbe.check(URL(string: "https://api.example.test")!, session: StubProtocol.session())

        StubProtocol.install { _, _ in .init(status: 502, json: nil) }
        do {
            try await CloudServerProbe.check(URL(string: "https://api.example.test")!, session: StubProtocol.session())
            XCTFail("502 must fail")
        } catch let error as CloudServerProbeError {
            XCTAssertEqual(error, .badStatus(502))
        }

        StubProtocol.install { _, _ in .init(status: 0, json: nil, error: .cannotConnectToHost) }
        do {
            try await CloudServerProbe.check(URL(string: "https://api.example.test")!, session: StubProtocol.session())
            XCTFail("network error must fail")
        } catch let error as CloudServerProbeError {
            guard case .unreachable = error else { return XCTFail("unexpected \(error)") }
        }
    }
}
