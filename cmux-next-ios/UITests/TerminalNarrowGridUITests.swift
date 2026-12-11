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

    /// The tab overview and back (quick, around the claim's 1 s release, and past it, twice), a
    /// pinch to it, the same with the keyboard up, the keyboard up and down, a swipe to the next
    /// terminal and back, and the app in the background (short, and past the Mac's 8 s lease).
    @MainActor
    private func leaveAndReturn(_ look: String) throws {
        let app = launch(look: look)
        check(app, "\(look)-0-open")

        zoomOut(app, hold: 0.3)
        check(app, "\(look)-1-overview-quick")
        for (n, hold) in [0.9, 1.1, 1.3, 2.5, 2.5].enumerated() {
            zoomOut(app, hold: hold)
            check(app, "\(look)-2-overview-\(n + 1)-\(hold)s")
        }
        // Out and back twice in a row, no wait between.
        zoomOut(app, hold: 1.2)
        zoomOut(app, hold: 1.2)
        check(app, "\(look)-3-overview-twice")

        pinchOut(app, hold: 2.5)
        check(app, "\(look)-4-pinch")

        raiseKeyboard(app)
        check(app, "\(look)-5-keyboard-up")
        zoomOut(app, hold: 2.5)
        check(app, "\(look)-6-keyboard-overview")
        raiseKeyboard(app)
        zoomOut(app, hold: 1.1)
        check(app, "\(look)-7-keyboard-overview-1.1s")
        raiseKeyboard(app)
        lowerKeyboard(app)
        check(app, "\(look)-8-keyboard-down")

        page(app, forward: true)
        pause(2.5)
        page(app, forward: false)
        check(app, "\(look)-9-next-tab-and-back")

        background(app, seconds: 2)
        check(app, "\(look)-10-background")
        background(app, seconds: 10)
        check(app, "\(look)-11-background-past-lease")

        zoomOut(app, hold: 2.5)
        check(app, "\(look)-12-overview-again")
    }

    /// Another phone shows the same terminal on a narrow screen for a while (the foldable's outer
    /// display, 36 columns), then leaves: while it claims, the grid is 40 columns (no shared grid
    /// is narrower while a view is 40 wide) and this page draws all 40; once it leaves, this
    /// phone's own width again.
    @MainActor func testAnotherNarrowPhoneComesAndGoesDark() throws { try otherPhone("dark") }
    @MainActor func testAnotherNarrowPhoneComesAndGoesLight() throws { try otherPhone("light") }

    @MainActor
    private func otherPhone(_ look: String) throws {
        let app = launch(look: look, script: "8:other=36x30;20:other=none")
        check(app, "\(look)-other-0-open")
        // The narrow phone claims at 8 s.
        _ = waitProbe(app, timeout: 15) { $0["macScript"] == "other=36x30" }
        check(app, "\(look)-other-1-narrow-phone", columns: 40)
        // It leaves at 20 s.
        _ = waitProbe(app, timeout: 20) { $0["macScript"] == "other=none" }
        check(app, "\(look)-other-2-left")
        zoomOut(app, hold: 2.5)
        check(app, "\(look)-other-3-overview")
    }

    // MARK: The check

    /// Within 10 s the page settles, and stays for 1.5 s, at one width: the Mac's PTY is the
    /// phone's own width (`columns`: another one), the mirror is that wide and fills the page,
    /// the app's last frame was laid out at it and drawn whole (each rule one row that wide),
    /// and no held still covers the screen.
    @MainActor
    private func check(_ app: XCUIApplication, _ step: String, columns: Int? = nil) {
        // A reading taken before the page was shown again is not this step's.
        pause(0.6)
        func good(_ probe: [String: String]) -> Bool {
            guard let phone = probe["termPhone"]?.split(separator: "x").first.flatMap({ Int($0) }),
                  let mirror = Int(probe["termMirror"] ?? ""), let ghostty = probe["termGhostty"]?.split(separator: "x").first.flatMap({ Int($0) }),
                  let parsing = probe["termGrid"], parsing == probe["termGhostty"],
                  let pty = probe["macPTY"]?.split(separator: "x").first.flatMap({ Int($0) }),
                  let content = probe["termContent"]?.split(separator: "x").first.flatMap({ Int($0) }),
                  let pct = Int(probe["termWidthPct"] ?? "") else { return false }
            let want = columns ?? phone
            // Every rule on the screen is one row as wide as the grid: a frame laid out wider
            // than the mirror it was fed to wraps its rules into two rows, which stay (the app
            // is idle, and the alternate screen does not reflow).
            return pty == want && mirror == want && ghostty == want && content == want && probe["termFreeze"] == "0"
                && probe["termRules"] == "\(want)" && (columns != nil || pct >= 95)
        }
        let deadline = Date().addingTimeInterval(10)
        var since: Date?
        while Date() < deadline {
            if good(probe(app)) {
                since = since ?? Date()
                if Date().timeIntervalSince(since!) >= 1.5 { break }
            } else {
                since = nil
            }
            pause(0.25)
        }
        let now = probe(app)
        let ok = good(now) && since.map { Date().timeIntervalSince($0) >= 1.5 } == true
        record(step, now, ok)
        shot(app, step)
        XCTAssertTrue(ok, "\(step): the page did not settle at one width: \(now.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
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

    /// The key row's keyboard key: the keyboard goes down.
    @MainActor
    private func lowerKeyboard(_ app: XCUIApplication) {
        let key = app.descendants(matching: .any)["terminal.key.keyboard"]
        if key.exists { key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        let deadline = Date().addingTimeInterval(5)
        while app.keyboards.count > 0, Date() < deadline { pause(0.2) }
        pause(0.5)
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
                                "-cmux-mobile-mock-mac-script", script, "-cmux-mobile-mock-mac-theme", look,
                                "-cmux-edge-probe", "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore"]
        app.launchArguments += ZeroArm.arguments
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

    /// The step's grids, printed and kept beside its screenshot (the run's console is not kept).
    @MainActor
    private func record(_ step: String, _ probe: [String: String], _ ok: Bool) {
        let keys = ["termMirror", "termPhone", "termHost", "termSent", "termGhostty", "termGrid", "termEarly", "termContent", "termRules", "termFreeze", "termWidthPct", "macPTY", "macScript"]
        let line = "CMUX_NARROW_GRID \(step) \(keys.map { "\($0)=\(probe[$0] ?? "-")" }.joined(separator: " ")): \(ok ? "ok" : "FAIL")"
        print(line)
        let attachment = XCTAttachment(string: line)
        attachment.name = "narrow-grid-\(step).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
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
