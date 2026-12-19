import XCTest

/// A top toast whose text runs to two lines (a title and its reason under it) centers its button
/// against the whole text block, not on the first line (Aziz, 2026-12-17, on the INTERNAL TestFlight:
/// "Try Again" sat level with "Chief didn't finish" above "Send your last message again."). The
/// shared toast draws every such toast, so one case covers them all. Mock data:
/// `-cmux-mobile-lose-next-create` loses the next create's link, so the toast reads "Couldn't create a
/// workspace on …" over "The connection to … dropped before it answered." with Retry. Light and dark,
/// each frame attached.
final class ToastActionCenteredUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testATwoLineToastCentersItsButtonLight() { walk("light") }

    @MainActor
    func testATwoLineToastCentersItsButtonDark() { walk("dark") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let new = app.descendants(matching: .any)["workspaces.new"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "\(look): New Workspace compose button\n\(app.debugDescription)")
        new.tap()
        let primary = app.descendants(matching: .any)["workspaces.new.primary"].firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "\(look): the compose panel's New Workspace\n\(app.debugDescription)")
        primary.tap()

        let title = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Couldn't create a workspace on")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 20), "\(look): the toast\n\(app.debugDescription)")
        let detail = app.descendants(matching: .any)["toast.detail"].firstMatch
        let action = app.descendants(matching: .any)["toast.action"].firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 5) && action.waitForExistence(timeout: 5),
                      "\(look): the toast's reason and Retry\n\(app.debugDescription)")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: 0.6)
        attach(app, "two-line-toast-\(look)")

        let block = title.frame.union(detail.frame)
        XCTAssertGreaterThan(detail.frame.minY, title.frame.minY + 4, "\(look): the reason is under the title (two lines)")
        XCTAssertEqual(action.frame.midY, block.midY, accuracy: 2,
                       "\(look): the button \(action.frame) centers on the text block \(block), not its first line \(title.frame)")
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-tab", "workspaces",
                                "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look, "-cmux-mobile-lose-next-create"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
