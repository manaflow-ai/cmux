import XCTest

/// PROTOTYPE gallery (TabsKitHistoryStyle, `-cmux-mobile-tab-history STYLE`): each page-history
/// style walked by hand on the production tab page, with real pages, on video
/// (`cmux-next-ios-sim.sh test ui=TabHistoryStylesUITests video`). Every style but Today keeps
/// top-left Back for leaving the tab; the page's back and forward live in the style's own control.
final class TabHistoryStylesUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// Three pages deep, one step back: back and forward both available.
    @MainActor private func launch(_ style: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-tab-history", style, "-cmux-mobile-tab-history-steps", "2",
                                "-cmux-mobile-tab-history-back", "1"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 20), "\(style) Back\n\(app.debugDescription)")
        pause(14)
        return app
    }

    @MainActor func testToday() {
        let app = launch("today")
        attach(app, "today-1-forward-history")
        app.buttons["Back"].tap()
        pause(3)
        attach(app, "today-2-back-walked-the-page")
        app.buttons["Back"].tap()
        pause(1.5)
        attach(app, "today-3-back-left-the-tab")
        XCTAssertTrue(app.staticTexts["tabHistory.left"].waitForExistence(timeout: 5)
                      || app.buttons["tabHistory.reopen"].exists, "Today leaves once the page has no history")
    }

    @MainActor func testSplitBack() { pageControls("split") }
    @MainActor func testAddressPill() { pageControls("address") }
    @MainActor func testThumbDock() { pageControls("dock") }

    /// The style's ← → walk the page; holding ← lists the history; the page's own scroll
    /// collapses the bar; top-left Back leaves at once whatever the page's history.
    @MainActor private func pageControls(_ style: String) {
        let app = launch(style)
        attach(app, "\(style)-1-forward-history")
        let back = app.buttons["Page Back"], forward = app.buttons["Page Forward"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), "\(style) Page Back\n\(app.debugDescription)")
        back.tap()
        pause(3)
        attach(app, "\(style)-2-page-back")
        forward.tap()
        pause(3)
        attach(app, "\(style)-3-page-forward")
        if style != "address" {
            back.press(forDuration: 1.0)
            pause(1)
            attach(app, "\(style)-4-hold-for-history")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
            pause(1)
        }
        app.webViews.firstMatch.swipeUp()
        pause(1.5)
        attach(app, "\(style)-5-scrolled-bar-collapsed")
        app.webViews.firstMatch.swipeDown()
        pause(1.5)
        leave(app, style)
    }

    @MainActor func testHoldBack() {
        let app = launch("hold")
        attach(app, "hold-1-dot-means-history")
        app.buttons["Back"].press(forDuration: 1.0)
        pause(1)
        attach(app, "hold-2-held-history-menu")
        let first = app.buttons["Terminal emulator"]
        if first.waitForExistence(timeout: 3) {
            first.tap()
            pause(3)
            attach(app, "hold-3-jumped-to-first-page")
        }
        // The page's own edge swipe still walks it.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)))
        pause(3)
        attach(app, "hold-4-edge-swipe-forward")
        leave(app, "hold")
    }

    /// The developer switch `tabs.history` flips the style live through `cmux-dev://switch`: the dock's
    /// ‹ › go away under Today, come back inside the address field, and the tab stays open throughout.
    @MainActor func testSwitchLinkFlipsStyleLive() {
        let app = launch("dock")
        let pageBack = app.buttons["Page Back"]
        XCTAssertTrue(pageBack.waitForExistence(timeout: 5), "dock Page Back\n\(app.debugDescription)")
        attach(app, "switch-1-dock")
        app.open(URL(string: "cmux-dev://switch?name=tabs.history&value=today")!)
        XCTAssertTrue(waitForAbsence(pageBack), "Today has no page controls\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Back"].exists && !app.staticTexts["tabHistory.left"].exists, "the tab stays open")
        pause(1)
        attach(app, "switch-2-today")
        app.open(URL(string: "cmux-dev://switch?name=tabs.history&value=address")!)
        XCTAssertTrue(pageBack.waitForExistence(timeout: 5), "Address Pill's ‹ ›\n\(app.debugDescription)")
        pause(1)
        attach(app, "switch-3-address")
        app.open(URL(string: "cmux-dev://switch?name=tabs.history&reset=1")!)
        XCTAssertTrue(pageBack.waitForExistence(timeout: 5), "the default dock is back")
        XCTAssertTrue(app.buttons["Back"].exists && !app.staticTexts["tabHistory.left"].exists, "the tab stays open")
        pause(1)
        attach(app, "switch-4-reset-dock")
    }

    @MainActor private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [gone], timeout: timeout) == .completed
    }

    @MainActor private func leave(_ app: XCUIApplication, _ style: String) {
        app.buttons["Back"].tap()
        XCTAssertTrue(app.staticTexts["tabHistory.left"].waitForExistence(timeout: 5)
                      || app.buttons["tabHistory.reopen"].waitForExistence(timeout: 2), "\(style): Back leaves at once")
        pause(1)
        attach(app, "\(style)-9-back-left-the-tab")
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
