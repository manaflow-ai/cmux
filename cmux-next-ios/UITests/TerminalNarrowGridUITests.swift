import XCTest

/// Aziz, 2026-12-05: "why is the terminal so clipped like this". A terminal tab running Claude
/// Code's full-screen view drew its grid in a strip on the left of the page: the Mac's program
/// laid out at the phone's 58 columns, the phone's mirror only 36 wide, the right ~40 % empty.
///
/// The terminals attach through the real attach path to an in-process Mac whose own pane is
/// 36x14 and shares each terminal's grid with the phone's claim under the daemon's default
/// `smallest` policy (`-cmux-mobile-mock-mac-terminals pane`, `MockMacPane`): while the page is
/// on screen the Mac's PTY is the phone's width; a page that leaves gives the grid back to the
/// Mac's narrow pane. After each way of leaving the page and coming back, the mirror must be the
/// phone's own width again, as wide as the Mac's PTY, filling the page.
///
/// The DEBUG probe (`-cmux-edge-probe`) reads the page's grids: `termMirror` (the mirror's
/// columns), `termPhone` (the phone's grid), `termHost` (the Mac's grid drawn), `termWidthPct`
/// (the mirror's share of the page's width) and `macPTY` (the Mac's PTY).
///
///     scripts/ios-live/ios-live test test ui=TerminalNarrowGridUITests video
final class TerminalNarrowGridUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testLeavingAndReturningKeepsThePhonesWidthDark() throws { try leaveAndReturn("dark") }
    @MainActor func testLeavingAndReturningKeepsThePhonesWidthLight() throws { try leaveAndReturn("light") }

    /// The tab overview and back (quick, and past the claim's 1 s release, twice), a pinch to
    /// it, the same with the keyboard up, a swipe to the next terminal and back, and the app
    /// in the background (short, and past the Mac's 8 s lease).
    @MainActor
    private func leaveAndReturn(_ look: String) throws {
        let app = launch(look: look)
        check(app, "\(look)-0-open")

        zoomOut(app, hold: 0.5)
        check(app, "\(look)-1-overview-quick")
        zoomOut(app, hold: 2.5)
        check(app, "\(look)-2-overview-1")
        zoomOut(app, hold: 2.5)
        check(app, "\(look)-3-overview-2")

        pinchOut(app, hold: 2.5)
        check(app, "\(look)-4-pinch")

        raiseKeyboard(app)
        check(app, "\(look)-5-keyboard-up")
        zoomOut(app, hold: 2.5)
        check(app, "\(look)-6-keyboard-overview")
        raiseKeyboard(app)
        zoomOut(app, hold: 0.4)
        check(app, "\(look)-7-keyboard-overview-quick")

        page(app, forward: true)
        pause(2.5)
        page(app, forward: false)
        check(app, "\(look)-8-next-tab-and-back")

        background(app, seconds: 2)
        check(app, "\(look)-9-background")
        background(app, seconds: 10)
        check(app, "\(look)-10-background-past-lease")

        zoomOut(app, hold: 2.5)
        check(app, "\(look)-11-overview-again")
    }

    /// Another phone shows the same terminal on a narrow screen for a while (the foldable's outer
    /// display), then leaves: the grid is the narrow phone's while it claims, and this phone's
    /// own width once it leaves.
    @MainActor func testAnotherNarrowPhoneComesAndGoesDark() throws { try otherPhone("dark") }
    @MainActor func testAnotherNarrowPhoneComesAndGoesLight() throws { try otherPhone("light") }

    @MainActor
    private func otherPhone(_ look: String) throws {
        let app = launch(look: look, script: "6:other=36x30;14:other=none")
        check(app, "\(look)-other-0-open")
        // The narrow phone claims at 6 s: every view of the terminal is 36 wide then.
        let narrow = waitProbe(app, timeout: 15) { $0["macScript"] == "other=36x30" && $0["termMirror"] == "36" }
        record("\(look)-other-1-narrow-phone", probe(app), narrow)
        shot(app, "\(look)-other-1-narrow-phone")
        XCTAssertTrue(narrow, "the other phone's 36 columns were not drawn: \(probe(app))")
        // It leaves at 14 s.
        _ = waitProbe(app, timeout: 15) { $0["macScript"] == "other=none" }
        check(app, "\(look)-other-2-left")
        zoomOut(app, hold: 2.5)
        check(app, "\(look)-other-3-overview")
    }

    // MARK: The check

    /// Within 6 s, the mirror is the phone's own width and the Mac's PTY is too, and the
    /// mirror fills the page (at least 95 % of its width).
    @MainActor
    private func check(_ app: XCUIApplication, _ step: String) {
        let ok = waitProbe(app, timeout: 6) { probe in
            guard let phone = probe["termPhone"]?.split(separator: "x").first, let mirror = probe["termMirror"],
                  let pty = probe["macPTY"]?.split(separator: "x").first, let pct = Int(probe["termWidthPct"] ?? "") else { return false }
            return mirror == String(phone) && pty == phone && pct >= 95
        }
        let now = probe(app)
        record(step, now, ok)
        shot(app, step)
        XCTAssertTrue(ok, "\(step): the mirror is not the phone's width: \(now.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
    }

    @MainActor
    private func waitProbe(_ app: XCUIApplication, timeout: TimeInterval, _ ok: ([String: String]) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !ok(probe(app)) {
            if Date() > deadline { return false }
            pause(0.25)
        }
        return true
    }

    // MARK: Triggers

    @MainActor
    private func zoomOut(_ app: XCUIApplication, hold: TimeInterval) {
        let tabs = tabsButton(app)
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "the Tabs button\n\(app.debugDescription)")
        tabs.tap()
        XCTAssertTrue(app.buttons["tabs.overview.done"].waitForExistence(timeout: 8), "the grid did not open")
        pause(hold)
        closeGrid(app)
    }

    @MainActor
    private func pinchOut(_ app: XCUIApplication, hold: TimeInterval) {
        app.windows.firstMatch.pinch(withScale: 0.4, velocity: -2)
        if !app.buttons["tabs.overview.done"].waitForExistence(timeout: 4) {
            // The pinch did not reach the grid on this host: the Tabs button instead.
            tabsButton(app).tap()
        }
        XCTAssertTrue(app.buttons["tabs.overview.done"].waitForExistence(timeout: 8), "the grid did not open")
        pause(hold)
        closeGrid(app)
    }

    /// Back to the page from the grid: Done, by its point (bottom right).
    @MainActor
    private func closeGrid(_ app: XCUIApplication) {
        let done = app.buttons["tabs.overview.done"]
        guard done.waitForExistence(timeout: 5) else { return }
        let frame = done.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.maxX - 24, dy: frame.midY)).tap()
        let deadline = Date().addingTimeInterval(8)
        while done.exists, Date() < deadline { pause(0.1) }
        XCTAssertFalse(done.exists, "Done did not close the grid")
    }

    @MainActor
    private func raiseKeyboard(_ app: XCUIApplication) {
        let field = app.textViews["terminal.composer.field"]
        if field.waitForExistence(timeout: 5) { field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        let deadline = Date().addingTimeInterval(8)
        while app.keyboards.count == 0, Date() < deadline { pause(0.2) }
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.3), button.isHittable { button.tap() }
        }
        pause(1.5)
    }

    /// A swipe on the tab strip to the next tab (or back).
    @MainActor
    private func page(_ app: XCUIApplication, forward: Bool) {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 5) else {
            XCTFail("no tab strip\n\(app.debugDescription)")
            return
        }
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: forward ? -150 : 150, dy: 0)),
                     withVelocity: 300, thenHoldForDuration: 0.3)
        pause(1.0)
    }

    @MainActor
    private func background(_ app: XCUIApplication, seconds: TimeInterval) {
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackgroundSuspended, timeout: 6) || app.wait(for: .runningBackground, timeout: 2)
        pause(seconds)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        pause(0.5)
    }

    // MARK: Launch and probe

    @MainActor
    private func launch(look: String, script: String = "") -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_TAB"] = "t-strip-solo"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] = "attached"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-tabs",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                                "-cmux-mobile-mock-mac-script", script,
                                "-cmux-edge-probe", "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore"]
        app.launch()
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 30), "the terminal page\n\(app.debugDescription)")
        // Attached and drawn: the Mac's PTY and the page's grids are in the probe.
        _ = waitProbe(app, timeout: 20) { $0["macPTY"] != nil && $0["termMirror"] != nil }
        pause(1.0)
        return app
    }

    @MainActor
    private func tabsButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
    }

    @MainActor
    private func probe(_ app: XCUIApplication) -> [String: String] {
        let element = app.descendants(matching: .any)["edge.probe"]
        guard element.exists, let value = element.value as? String else { return [:] }
        var out: [String: String] = [:]
        for pair in value.split(separator: " ") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { out[String(parts[0])] = String(parts[1]) }
        }
        return out
    }

    private func record(_ step: String, _ probe: [String: String], _ ok: Bool) {
        let keys = ["termMirror", "termPhone", "termHost", "termSent", "termGhostty", "termWidthPct", "macPTY", "macScript"]
        print("CMUX_NARROW_GRID \(step) \(keys.map { "\($0)=\(probe[$0] ?? "-")" }.joined(separator: " ")): \(ok ? "ok" : "FAIL")")
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "narrow-grid-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
