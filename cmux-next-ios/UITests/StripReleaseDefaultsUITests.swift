import XCTest

/// The paged strip with the values a Release build (TestFlight, App Store) takes: the quick slide
/// off (`CmuxMobilePreferences.defaultQuickSlide` is "off" without DEBUG, and Release removes every
/// stored developer switch), against the DEV default (the dock). A drag past half a chip pages to
/// the next tab, a fling pages one, and a drag back returns. With the quick slide off the run
/// also takes Release's toolbar placement (the bottom thumb row).
final class StripReleaseDefaultsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testDragPagesQuickSlideOff() throws { try run(quickSlide: "off") }
    @MainActor func testDragPagesQuickSlideDock() throws { try run(quickSlide: "dock") }
    @MainActor func testChipTapQuickSlideOff() throws { try tap(quickSlide: "off") }
    @MainActor func testChipTapQuickSlideDock() throws { try tap(quickSlide: "dock") }

    /// A tap on the chip right of the active one (its middle, then its visible leading part).
    @MainActor
    private func tap(quickSlide: String) throws {
        let app = open(quickSlide)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.0)
        let ho = app.buttons["tabs.strip.chip.t-strip-ho"]
        XCTAssertTrue(ho.waitForExistence(timeout: 5))
        let f = ho.frame
        print("CMUX_STRIP_RELEASE \(quickSlide) tap ho frame=\(f) strip=\(strip.frame)")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: min(f.midX, strip.frame.maxX - 40), dy: f.midY)).tap()
        pause(1.0)
        print("CMUX_STRIP_RELEASE \(quickSlide) tap -> \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
        shot(app, "\(quickSlide)-10-tap")
        XCTAssertEqual(activeID(app), "t-strip-ho", "\(quickSlide): a tapped chip becomes the tab")
    }

    @MainActor
    private func open(_ quickSlide: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", "dark",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.tabs.quickSlide", quickSlide,
                                // Release builds keep the bottom thumb row (`defaultToolbarPlacement`).
                                "-devswitch.shell.toolbarPlacement", quickSlide == "off" ? "bottom" : "top"]
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        return app
    }

    @MainActor
    private func run(quickSlide: String) throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", "dark",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.tabs.quickSlide", quickSlide,
                                // Release builds keep the bottom thumb row (`defaultToolbarPlacement`).
                                "-devswitch.shell.toolbarPlacement", quickSlide == "off" ? "bottom" : "top"]
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "\(quickSlide)-00-rest")
        XCTAssertEqual(activeID(app), "t-strip-wellbeing", "starts on the first tab")
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))

        // A drag past the middle of a chip: the next tab.
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -150, dy: 0)), withVelocity: 300, thenHoldForDuration: 0.3)
        pause(1.0)
        print("CMUX_STRIP_RELEASE \(quickSlide) drag \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
        shot(app, "\(quickSlide)-01-drag")
        XCTAssertEqual(activeID(app), "t-strip-ho", "\(quickSlide): a drag past half a chip pages")

        // A fling: one more.
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)), withVelocity: 2500, thenHoldForDuration: 0)
        pause(1.0)
        print("CMUX_STRIP_RELEASE \(quickSlide) fling \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
        shot(app, "\(quickSlide)-02-fling")
        XCTAssertEqual(activeID(app), "t-strip-greeting", "\(quickSlide): a fling pages one chip")

        // Back.
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 150, dy: 0)), withVelocity: 300, thenHoldForDuration: 0.2)
        pause(1.0)
        print("CMUX_STRIP_RELEASE \(quickSlide) back \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
        shot(app, "\(quickSlide)-03-back")
        XCTAssertEqual(activeID(app), "t-strip-ho", "\(quickSlide): a drag right pages back")

        // A quick swipe as a thumb does it (short press, fast move, lifted at once).
        center.press(forDuration: 0.01, thenDragTo: center.withOffset(CGVector(dx: -90, dy: 0)), withVelocity: 1500, thenHoldForDuration: 0)
        pause(1.0)
        print("CMUX_STRIP_RELEASE \(quickSlide) swipe \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
        shot(app, "\(quickSlide)-04-swipe")
        XCTAssertEqual(activeID(app), "t-strip-greeting", "\(quickSlide): a quick thumb swipe pages")

        // A tab alone in its pane (most of a Mac's split workspaces have one): the strip lists that
        // pane only, so it has the one chip and New Tab, and a swipe has nowhere to go.
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        if tabs.waitForExistence(timeout: 5) { tabs.tap() }
        pause(1.2)
        let server = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'server'")).firstMatch
        if server.waitForExistence(timeout: 5), server.isHittable { server.tap() }
        pause(1.2)
        let chips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.map(\.identifier)
        print("CMUX_STRIP_RELEASE \(quickSlide) one-tab-pane chips=\(chips) active=\(activeID(app) ?? "-")")
        shot(app, "\(quickSlide)-05-one-tab-pane")
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 150, dy: 0)), withVelocity: 300, thenHoldForDuration: 0.2)
        pause(1.0)
        print("CMUX_STRIP_RELEASE \(quickSlide) one-tab-pane right \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
        shot(app, "\(quickSlide)-06-one-tab-pane-right")
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -150, dy: 0)), withVelocity: 300, thenHoldForDuration: 0.2)
        pause(1.0)
        print("CMUX_STRIP_RELEASE \(quickSlide) one-tab-pane left \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-") menu=\(app.descendants(matching: .any)["tabs.newTabMenu"].exists)")
        shot(app, "\(quickSlide)-07-one-tab-pane-left")
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "strip-release-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
