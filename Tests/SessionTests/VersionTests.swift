import AppUI
import DictationContracts
import Foundation
import XCTest

final class VersionTests: XCTestCase {
    @MainActor func testHeyTypeMenuBarUsesNamedTemplateAtNativeSize() {
        let icon = HeyTypeStatusIcon.idle
        XCTAssertEqual(AppVersion.productName, "HeyType")
        XCTAssertEqual(icon.accessibilityDescription, AppVersion.productName)
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(icon.size, CGSize(width: 18, height: 18))
    }

    func testVersionReportsTheRunningBuildAndCopiesBothFields() {
        let app = AppVersion(info: [
            "CFBundleShortVersionString": " 7.8.9\n",
            "CFBundleVersion": "123",
            "CFBundleInfoDictionaryVersion": "6.0"
        ])
        XCTAssertEqual(app.version, "7.8.9")
        XCTAssertEqual(app.build, "123")
        XCTAssertEqual(app.displayString, "HeyType 7.8.9 (123)")
        XCTAssertEqual(AppVersion(), AppVersion(info: Bundle.main.infoDictionary))
    }

    func testUnavailableMetadataNeverInventsAnInstalledVersion() {
        XCTAssertEqual(AppVersion(info: nil).displayString, "HeyType — (—)")
        let partial = AppVersion(info: ["CFBundleVersion": "42", "CFBundleShortVersionString": " \t"])
        XCTAssertEqual(partial.version, "—")
        XCTAssertEqual(partial.build, "42")
    }
}
