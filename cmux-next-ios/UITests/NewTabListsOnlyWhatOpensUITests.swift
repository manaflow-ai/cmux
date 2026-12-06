import XCTest

/// Redundant-UI audit workspaces-35 (I62): New Tab listed kinds the Mac couldn't open as ordinary
/// rows, with the same title and icon as a working one, and a tap only toasted why. On an older Mac
/// that does not stream browser tabs, New Tab now has no New Browser Tab row. A Mac that streams
/// them still lists it. Frames: the menu in light and dark, for both Macs.
final class NewTabListsOnlyWhatOpensUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testOlderMacListsNoBrowserRow() {
        for look in ["light", "dark"] {
            let app = openNewTabMenu(look: look, extra: ["-cmux-mobile-no-browser-stream"])
            XCTAssertTrue(row(app, "New Terminal").exists, "\(look): New Terminal listed\n\(app.debugDescription)")
            XCTAssertFalse(row(app, "New Browser Tab").exists, "\(look): no New Browser Tab on a Mac that can't open one\n\(app.debugDescription)")
            attach(app, "older-mac-new-tab-\(look)")
            app.terminate()
        }
    }

    @MainActor
    func testStreamingMacListsTheBrowserRow() {
        for look in ["light", "dark"] {
            let app = openNewTabMenu(look: look, extra: [])
            XCTAssertTrue(row(app, "New Browser Tab").exists, "\(look): New Browser Tab listed\n\(app.debugDescription)")
            attach(app, "streaming-mac-new-tab-\(look)")
            app.terminate()
        }
    }

    @MainActor
    private func openNewTabMenu(look: String, extra: [String]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look] + extra
        app.launch()
        app.passFirstRunSetup()
        let workspace = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        workspace.tap()
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 20), "Tabs button\n\(app.debugDescription)")
        tabs.tap()
        let new = app.buttons["New"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 20), "New button\n\(app.debugDescription)")
        new.tap()
        XCTAssertTrue(row(app, "New Terminal").waitForExistence(timeout: 10), "the New Tab menu opened\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
