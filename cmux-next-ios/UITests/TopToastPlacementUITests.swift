import XCTest

/// The app's top toast (`cmuxMobileToast`, the shell's `toast` that about 25 callers set) sits under
/// the screen's navigation bar, as every other top banner does, never on the bar's row: there its
/// ends ran under the menu and filter buttons and the title showed through its glass. With a page's
/// own banner up ("Reconnecting…"), it sits under that banner instead of over it.
///
/// Mock data: `-cmux-mobile-refuse-next-create` makes the next New Workspace fail with the Mac's
/// reason, which the shell's toast says ("Couldn't create a workspace on …"). Every frame is read
/// from accessibility; each case attaches its screen, light and dark.
final class TopToastPlacementUITests: XCTestCase {
    override func setUp() {
        // Each look runs, so a failure still leaves both frames.
        continueAfterFailure = true
    }

    @MainActor
    func testTheToastSitsUnderTheNavigationBar() {
        for look in Self.looks {
            let app = launch([], look: look)
            let bar = app.navigationBars["Workspaces"]
            XCTAssertTrue(bar.waitForExistence(timeout: 10), "\(look): the Workspaces bar\n\(app.debugDescription)")
            let buttons = bar.buttons.allElementsBoundByIndex.map(\.frame).filter { !$0.isEmpty }
            XCTAssertFalse(buttons.isEmpty, "\(look): the bar's menu and filter buttons are found\n\(app.debugDescription)")
            tapNewWorkspace(app)
            let toast = toastTitle(app)
            XCTAssertTrue(toast.waitForExistence(timeout: 20), "\(look): the toast\n\(app.debugDescription)")
            settle(0.6)
            attach(app, "top-toast-under-bar-\(look)")
            let frame = toast.frame
            XCTAssertGreaterThanOrEqual(frame.minY, bar.frame.maxY,
                                        "\(look): the toast's text (\(frame)) is on the bar's row (\(bar.frame))")
            for button in buttons {
                XCTAssertFalse(frame.intersects(button), "\(look): the toast (\(frame)) covers a bar button (\(button))")
            }
            app.terminate()
        }
    }

    @MainActor
    func testTheToastSitsUnderAPageBanner() {
        for look in Self.looks {
            let app = launch(["-cmux-mobile-banner-demo", "reconnecting"], look: look)
            let bar = app.navigationBars["Workspaces"]
            XCTAssertTrue(bar.waitForExistence(timeout: 10), "\(look): the Workspaces bar\n\(app.debugDescription)")
            let banner = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS[c] %@", "Reconnecting")).firstMatch
            XCTAssertTrue(banner.waitForExistence(timeout: 20), "\(look): the Reconnecting banner\n\(app.debugDescription)")
            tapNewWorkspace(app)
            let toast = toastTitle(app)
            XCTAssertTrue(toast.waitForExistence(timeout: 20), "\(look): the toast\n\(app.debugDescription)")
            settle(0.6)
            attach(app, "top-toast-under-banner-\(look)")
            let frame = toast.frame
            XCTAssertGreaterThanOrEqual(frame.minY, bar.frame.maxY,
                                        "\(look): the toast's text (\(frame)) is on the bar's row (\(bar.frame))")
            XCTAssertTrue(banner.exists, "\(look): the banner stays up")
            XCTAssertGreaterThanOrEqual(frame.minY, banner.frame.maxY,
                                        "\(look): the toast's text (\(frame)) is over the banner (\(banner.frame))")
            app.terminate()
        }
    }

    private static let looks = ["light", "dark"]

    @MainActor
    private func toastTitle(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Couldn't create a workspace on")).firstMatch
    }

    @MainActor
    private func launch(_ extra: [String], look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-refuse-next-create"] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func tapNewWorkspace(_ app: XCUIApplication) {
        let new = app.descendants(matching: .any)["workspaces.new"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button\n\(app.debugDescription)")
        new.tap()
        let primary = app.descendants(matching: .any)["workspaces.new.primary"].firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the compose panel's New Workspace\n\(app.debugDescription)")
        primary.tap()
    }

    private func settle(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
