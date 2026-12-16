import DictationContracts
import XCTest

final class PermissionStepTests: XCTestCase {
    @MainActor func testAccessibilityFirstClickOnlyRequestsAndRetryRequestsBeforeOpeningSettings() {
        var requests = 0, opens = 0
        let first = PermissionStep.accessibility(trusted: false, requested: false)
        first.perform(request: { requests += 1 }, openSettings: { opens += 1 })
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(opens, 0)
        let next = PermissionStep.accessibility(trusted: false, requested: true)
        XCTAssertEqual(next, .requestAndOpenSettings)
        XCTAssertEqual(opens, 0)
        next.perform(request: { requests += 1 }, openSettings: {
            XCTAssertEqual(requests, 2)
            opens += 1
        })
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(opens, 1)
    }

    @MainActor func testDeletedAccessibilityEntryCanBeRequestedAgainWithoutRelaunch() {
        var events = [String]()
        var listed = false
        for _ in 0..<2 {
            // Removal leaves the same trust result as a listed but disabled app.
            listed = false
            let step = PermissionStep.accessibility(trusted: false, requested: true)
            step.perform(request: {
                events.append("request")
                listed = true
            }, openSettings: {
                XCTAssertTrue(listed)
                events.append("settings")
            })
        }
        XCTAssertEqual(events, ["request", "settings", "request", "settings"])
        PermissionStep.accessibility(trusted: true, requested: true)
            .perform(request: { XCTFail("Already trusted") }, openSettings: { XCTFail("Already trusted") })
    }

    @MainActor func testDenyingMicrophoneNeverOpensSettingsInTheSameAction() {
        var authorized = false
        var undetermined = true
        var opens = 0
        PermissionStep.microphone(authorized: authorized, undetermined: undetermined)
            .perform(request: { undetermined = false }, openSettings: { opens += 1 })
        XCTAssertFalse(undetermined)
        let step = PermissionStep.microphone(authorized: authorized, undetermined: undetermined)
        XCTAssertEqual(step, .openSettings)
        XCTAssertEqual(opens, 0)
        step.perform(request: { XCTFail("Requested twice") }, openSettings: { opens += 1 })
        XCTAssertEqual(opens, 1)
        authorized = true
        XCTAssertEqual(PermissionStep.microphone(authorized: authorized, undetermined: false), .allowed)
    }

    @MainActor func testGrantedPermissionsHaveNoExternalEffects() {
        for step in [PermissionStep.accessibility(trusted: true, requested: true),
                     .microphone(authorized: true, undetermined: false)] {
            step.perform(request: { XCTFail("Unexpected prompt") }, openSettings: { XCTFail("Unexpected navigation") })
        }
    }
}
