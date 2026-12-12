import AppKit
@testable import AppUI
import XCTest

final class WorkspaceCloseTests: XCTestCase {
    @MainActor func testClosingAnotherPanelKeepsKeyDraftAndConfirmations() {
        let workspace = NSObject()
        let transient = NSObject()
        let closePanel = Notification(name: NSWindow.willCloseNotification, object: transient)
        XCTAssertFalse(PreferencesModel.closesWorkspace(closePanel, owner: workspace))
        XCTAssertFalse(PreferencesModel.closesWorkspace(closePanel, owner: nil))
        let blur = Notification(name: NSWindow.didResignKeyNotification, object: workspace)
        XCTAssertFalse(PreferencesModel.closesWorkspace(blur, owner: workspace))
    }

    @MainActor func testClosingWorkspaceStillClearsSensitiveDrafts() {
        let workspace = NSObject()
        let close = Notification(name: NSWindow.willCloseNotification, object: workspace)
        XCTAssertTrue(PreferencesModel.closesWorkspace(close, owner: workspace))
    }
}
