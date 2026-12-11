import XCTest

/// A top toast that stays up while the screen changes moves with it: after a tab switch it sits
/// right under the new screen's navigation bar, not where it sat on the old screen. The follow-up to
/// TopToastPlacementUITests, which checks the place a toast takes when it appears.
///
/// Mock data: `-cmux-mobile-lose-next-create` makes the next New Workspace fail with Retry, which
/// keeps the shell's toast up for 8 s ("Couldn't create a workspace on …"), and
/// `-cmux-mobile-banner-demo reconnecting` puts "Reconnecting…" under Workspaces' bar, so the toast
/// starts under that banner. Settings has no banner: there the toast must come up to Settings' bar.
/// Light and dark; each frame is attached.
final class TopToastMovesWithScreenUITests: XCTestCase {
    /// The toast's text starts this far under the bar at most: the toast's 8 pt gap, its card's
    /// 8 pt inset and some slack (the Reconnecting banner alone is 52 pt with its gaps).
    static let reach: CGFloat = 32

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testTheToastMovesToTheSettingsTabsBar() {
        for look in ["light", "dark"] {
            let app = raise(look)
            // Fast: the toast lives 8 s.
            app.tabBars.buttons["Settings"].tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "\(look): Settings' bar\n\(app.debugDescription)")
            check(app, "settings-\(look)")
            app.terminate()
        }
    }

    /// A push: Settings' Accent color page, then back (a pop), so a stuck end-of-push measure shows.
    @MainActor
    func testTheToastMovesToAPushedPagesBar() {
        for look in ["light", "dark"] {
            let app = raise(look)
            app.tabBars.buttons["Settings"].tap()
            let settings = app.navigationBars["Settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 5), "\(look): Settings' bar\n\(app.debugDescription)")
            let row = app.descendants(matching: .any)["settings.accentColor"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), "\(look): Accent color\n\(app.debugDescription)")
            row.tap()
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: settings)
            XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 5), .completed, "\(look): the page pushes\n\(app.debugDescription)")
            check(app, "pushed-\(look)")
            app.navigationBars.firstMatch.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(settings.waitForExistence(timeout: 5), "\(look): back to Settings\n\(app.debugDescription)")
            check(app, "popped-\(look)")
            app.terminate()
        }
    }

    /// The toast's text sits under the screen's bar now, within ``reach``.
    @MainActor
    private func check(_ app: XCUIApplication, _ name: String) {
        settle(0.6)
        let toast = toastTitle(app)
        guard toast.exists else { return XCTFail("\(name): the toast expired before the check (it lives 8 s)") }
        attach(app, "top-toast-moved-\(name)")
        let bar = app.navigationBars.allElementsBoundByIndex.map(\.frame)
            .filter { !$0.isEmpty && $0.minY < 100 }.max { $0.maxY < $1.maxY }
        guard let bar else { return XCTFail("\(name): no navigation bar at the top\n\(app.debugDescription)") }
        let frame = toast.frame
        XCTAssertGreaterThanOrEqual(frame.minY, bar.maxY, "\(name): the toast's text (\(frame)) is on the bar (\(bar))")
        XCTAssertLessThanOrEqual(frame.minY, bar.maxY + Self.reach, "\(name): the toast's text (\(frame)) floats below the bar (\(bar))")
    }

    /// Workspaces with "Reconnecting…" and the sticky toast under it.
    @MainActor
    private func raise(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-lose-next-create", "-cmux-mobile-banner-demo", "reconnecting"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        let new = app.descendants(matching: .any)["workspaces.new"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button\n\(app.debugDescription)")
        new.tap()
        let primary = app.descendants(matching: .any)["workspaces.new.primary"].firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the compose panel's New Workspace\n\(app.debugDescription)")
        primary.tap()
        let toast = toastTitle(app)
        XCTAssertTrue(toast.waitForExistence(timeout: 20), "\(look): the toast\n\(app.debugDescription)")
        settle(0.4)
        let banner = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Reconnecting")).firstMatch
        XCTAssertTrue(banner.exists, "\(look): the Reconnecting banner\n\(app.debugDescription)")
        XCTAssertGreaterThanOrEqual(toast.frame.minY, banner.frame.maxY, "\(look): the toast starts under the banner")
        attach(app, "top-toast-raised-\(look)")
        return app
    }

    @MainActor
    private func toastTitle(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Couldn't create a workspace on")).firstMatch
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
