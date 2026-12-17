import XCTest

/// The New Workspace panel's rows stay out of VoiceOver while the panel is closed: they sit,
/// scaled to 0.4 and transparent, behind the + button, over the list's last rows. A rider who
/// swipes through the list must reach the + button, never an invisible "New Terminal Workspace".
final class ComposePanelClosedAccessibilityUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testClosedPanelRowsAreNotAccessibilityElements() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"]
        app.launch()
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        let terminal = app.descendants(matching: .any)["workspaces.newTerminal"]
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "closed-panel"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertFalse(terminal.exists, "a closed panel's New Terminal Workspace is reachable by VoiceOver\n\(app.debugDescription)")

        // Open, then closed again: the rows leave the tree again.
        let new = app.descendants(matching: .any)["workspaces.new"].firstMatch
        new.tap()
        XCTAssertTrue(terminal.waitForExistence(timeout: 5), "open panel shows New Terminal Workspace\n\(app.debugDescription)")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: gone, evaluatedWith: terminal)], timeout: 5), .completed,
                       "after closing, New Terminal Workspace is still an accessibility element\n\(app.debugDescription)")
    }
}
