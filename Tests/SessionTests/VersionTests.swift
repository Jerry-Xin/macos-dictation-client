import DictationContracts
import Foundation
import XCTest

final class VersionTests: XCTestCase {
    func testVersionReportsTheRunningBuildAndCopiesBothFields() {
        let app = AppVersion(info: [
            "CFBundleShortVersionString": " 7.8.9\n",
            "CFBundleVersion": "123",
            "CFBundleInfoDictionaryVersion": "6.0"
        ])
        XCTAssertEqual(app.version, "7.8.9")
        XCTAssertEqual(app.build, "123")
        XCTAssertEqual(app.displayString, "Voice Draft 7.8.9 (123)")
        XCTAssertEqual(AppVersion(), AppVersion(info: Bundle.main.infoDictionary))
    }

    func testUnavailableMetadataNeverInventsAnInstalledVersion() {
        XCTAssertEqual(AppVersion(info: nil).displayString, "Voice Draft — (—)")
        let partial = AppVersion(info: ["CFBundleVersion": "42", "CFBundleShortVersionString": " \t"])
        XCTAssertEqual(partial.version, "—")
        XCTAssertEqual(partial.build, "42")
    }
}
