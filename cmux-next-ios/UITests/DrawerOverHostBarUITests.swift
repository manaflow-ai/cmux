import XCTest

/// Aziz, 2026-12-15: "Taking a screenshot while the top toolbar menu is on pushes the menu behind
/// the toolbar." A pushed workspace's tab drawer opens over the navigation bar's row, and the bar's
/// Back and Tabs fade out with the kit's top row. A screenshot (the system's editor covers the app,
/// the app goes inactive, then active) brought Back and Tabs back over the open drawer, covering its
/// close button and title.
///
/// The test opens the drawer, then puts the app through what a screenshot does to it and what else
/// UIKit answers by redrawing the bar: the app leaving and coming back, and a light/dark change.
/// After each, Back and Tabs must still be gone and the drawer's close button must take the tap.
final class DrawerOverHostBarUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmux-mobile-term-no-intro"]
        app.launchArguments += TeamSwitcherLaunch.drawer
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Opens ws-cmux's page and its active tab's drawer (a tap on the strip's active chip).
    @MainActor
    private func openDrawer(_ app: XCUIApplication, _ step: String) -> XCUIElement? {
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 20), "\(step): no workspace row")
        row.tap()
        let tabs = app.navigationBars.buttons["workspace.tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 15), "\(step): no Tabs in the navigation bar")
        let active = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }
        guard let active else {
            XCTFail("\(step): no active strip chip")
            return nil
        }
        let frame = active.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        let drawer = app.descendants(matching: .any)["tabs.tabDrawer"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 5), "\(step): the drawer did not open")
        return drawer
    }

    /// The drawer is on top: the bar's Back and Tabs are gone, and the drawer's close button is the
    /// element at its own point.
    @MainActor
    private func expectDrawerOnTop(_ app: XCUIApplication, _ step: String) {
        // Give UIKit's bar a moment to redraw after the event, as the phone did right away.
        let drawer = app.descendants(matching: .any)["tabs.tabDrawer"]
        _ = drawer.waitForExistence(timeout: 5)
        // The system Back: the bar's first button on a pushed page (as WorkspacePushToolbarMorphUITests reads it).
        let back = app.navigationBars.buttons.element(boundBy: 0)
        let tabs = app.navigationBars.buttons["workspace.tabs"]
        let backShown = back.exists && back.isHittable
        let tabsShown = tabs.exists && tabs.isHittable
        let close = app.descendants(matching: .any)["tabs.tabDrawer.close"]
        let closeHittable = close.exists && close.isHittable
        let reading = "drawer=\(drawer.exists) back=\(backShown) tabs=\(tabsShown) close=\(closeHittable)"
        print("CMUX_DRAWER_OVER_BAR \(step) \(reading)")
        attach(app, "\(step) \(reading)")
        // The bar's alpha as the page holds it, and the last write it put back (DEBUG builds).
        let probe = app.descendants(matching: .any)["workspace.navPassThrough"]
        let line = probe.exists ? (probe.value as? String ?? "?") : "no probe"
        let held = XCTAttachment(string: line)
        held.name = "\(step) host bar alpha"
        held.lifetime = .keepAlways
        add(held)
        // The bar's own alpha, as the page reads it (DEBUG builds): 0 under the open drawer, whether
        // or not the accessibility tree has caught up with UIKit's last layout.
        if line.contains("barAlpha target=") {
            XCTAssertTrue(line.contains("alpha=0.0 "), "\(step): the bar is not faded under the open drawer (\(line))")
        }
        XCTAssertTrue(drawer.exists, "\(step): the drawer closed")
        XCTAssertFalse(backShown || tabsShown, "\(step): the bar's Back or Tabs is over the open drawer (\(reading))")
        XCTAssertTrue(closeHittable, "\(step): the drawer's close button is covered (\(reading))")
    }

    @MainActor
    func testDrawerStaysOverTheBarThroughAppSwitch() {
        let app = launch("dark")
        guard openDrawer(app, "switch") != nil else { return }
        expectDrawerOnTop(app, "switch-1-open")
        // What the screenshot editor does to the app: it leaves the foreground and comes back.
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackgroundSuspended, timeout: 5)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "switch: the app did not come back")
        expectDrawerOnTop(app, "switch-2-back")
        // And again: each return redraws the bar.
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackgroundSuspended, timeout: 5)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "switch: the app did not come back")
        expectDrawerOnTop(app, "switch-3-back-again")
        expectBarBackAfterClose(app, "switch-4-closed")
    }

    @MainActor
    func testDrawerStaysOverTheBarThroughAppearanceChange() {
        let app = launch("dark")
        guard openDrawer(app, "look") != nil else { return }
        expectDrawerOnTop(app, "look-1-open")
        XCUIDevice.shared.appearance = .light
        expectDrawerOnTop(app, "look-2-light")
        XCUIDevice.shared.appearance = .dark
        expectDrawerOnTop(app, "look-3-dark")
        expectBarBackAfterClose(app, "look-4-closed")
    }

    /// Closing the drawer brings Back and Tabs back: the bar is not held faded.
    @MainActor
    private func expectBarBackAfterClose(_ app: XCUIApplication, _ step: String) {
        let close = app.descendants(matching: .any)["tabs.tabDrawer.close"]
        guard close.exists && close.isHittable else {
            XCTFail("\(step): the drawer's close button is not there to close it")
            return
        }
        close.tap()
        let drawer = app.descendants(matching: .any)["tabs.tabDrawer"]
        _ = drawer.waitForNonExistence(timeout: 5)
        let tabs = app.navigationBars.buttons["workspace.tabs"]
        let shown = tabs.waitForExistence(timeout: 3) && tabs.isHittable
        attach(app, "\(step) drawer=\(drawer.exists) tabs=\(shown)")
        XCTAssertTrue(shown, "\(step): Tabs did not come back after the drawer closed")
    }
}
