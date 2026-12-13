import XCTest

/// Aziz, 2026-12-12 (Claude Code in a terminal tab, keyboard down): "The terminal sizes are being
/// underestimated on first launch of tabs ... only after toggling the keyboard does it adjust
/// properly." On a tab's first open the full-screen app drew its grid some rows short of the key
/// row, the bottom of the page empty; showing and hiding the keyboard brought the rows the page
/// has.
///
/// The terminals attach through the real attach path to an in-process Mac (`MockMacPane`) whose
/// own pane is taller than the phone, so the phone's claim alone sets the rows. On each first open
/// (the workspace's tab, then the next tab in the strip) the page must settle, with the keyboard
/// never shown, at the rows a keyboard toggle gives it: the Mac's PTY at the phone's grid, that
/// grid drawn, and the app's last frame laid out at it.
///
///     scripts/ios-live/ios-live test test ui=TerminalFirstOpenRowsUITests video
final class TerminalFirstOpenRowsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testFirstOpenHasTheRowsAKeyboardToggleGivesDark() throws { try firstOpen("dark") }
    @MainActor func testFirstOpenHasTheRowsAKeyboardToggleGivesLight() throws { try firstOpen("light") }

    @MainActor
    private func firstOpen(_ look: String) throws {
        let app = launch(look: look)
        trace(app, "\(look)-0-open")
        let opened = settled(app, "\(look)-1-first-open")

        // The next terminal tab in the strip, opened for the first time.
        page(app, forward: true)
        trace(app, "\(look)-2-next-tab-open")
        let next = settled(app, "\(look)-3-next-tab-first-open")

        // The keyboard up and down: the rows the page has with the keyboard down.
        raiseKeyboard(app)
        lowerKeyboard(app)
        let toggled = settled(app, "\(look)-4-after-keyboard-toggle")
        XCTAssertNotNil(toggled, "after a keyboard toggle the page did not settle")
        if let toggled {
            XCTAssertEqual(next?.rows, toggled.rows,
                           "the next tab's first open had \(next?.rows ?? -1) rows; the keyboard toggle gave it \(toggled.rows)")
        }

        page(app, forward: false)
        let back = settled(app, "\(look)-5-back-to-first-tab")
        if let opened, let back {
            XCTAssertEqual(opened.rows, back.rows, "the first tab's first open had \(opened.rows) rows; back on it, \(back.rows)")
        }
        if let opened, let toggled {
            XCTAssertEqual(opened.rows, toggled.rows,
                           "the first open had \(opened.rows) rows; a keyboard toggle on a page the same size gave \(toggled.rows)")
        }
    }

    // MARK: The check

    struct Grid: Equatable { var columns: Int; var rows: Int }

    static func grid(_ text: String?) -> Grid? {
        guard let parts = text?.split(separator: "x"), parts.count == 2,
              let columns = Int(parts[0]), let rows = Int(parts[1]) else { return nil }
        return Grid(columns: columns, rows: rows)
    }

    /// Within 10 s, with the keyboard down, the page settles (for 1.5 s) where the Mac's PTY is the
    /// phone's grid (`termPhone`), the page draws that grid (`termHost`), the app's last frame was
    /// laid out at it (`termContent`) and no still covers the screen. Returns the phone's grid then.
    @MainActor
    @discardableResult
    private func settled(_ app: XCUIApplication, _ step: String) -> Grid? {
        pause(0.6)
        func good(_ probe: [String: String]) -> Bool {
            guard let phone = Self.grid(probe["termPhone"]), let pty = Self.grid(probe["macPTY"]),
                  let host = Self.grid(probe["termHost"]), let content = Self.grid(probe["termContent"]) else { return false }
            return pty == phone && host == phone && content == phone && probe["termFreeze"] == "0"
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
        XCTAssertFalse(app.keyboards.count > 0, "\(step): the keyboard is up")
        record(step, now, ok)
        shot(app, step)
        XCTAssertTrue(ok, "\(step): the page did not settle at the phone's grid: \(Self.describe(now))")
        return Self.grid(now["termPhone"])
    }

    /// The probe every 0.2 s for 3 s after an open: how the grids got where they are.
    @MainActor
    private func trace(_ app: XCUIApplication, _ step: String) {
        var lines: [String] = []
        let start = Date()
        while Date().timeIntervalSince(start) < 3 {
            let now = probe(app)
            lines.append(String(format: "%.1f ", Date().timeIntervalSince(start)) + Self.describe(now))
            pause(0.2)
        }
        let attachment = XCTAttachment(string: lines.joined(separator: "\n") + "\n")
        attachment.name = "first-open-trace-\(step).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("CMUX_FIRST_OPEN_TRACE \(step)\n" + lines.joined(separator: "\n"))
    }

    static let keys = ["termPhone", "termSent", "termSends", "macLog", "termHost", "macPTY", "termContent", "termMirror", "termGhostty", "termFreeze"]

    static func describe(_ probe: [String: String]) -> String {
        keys.map { "\($0)=\(probe[$0] ?? "-")" }.joined(separator: " ")
    }

    // MARK: Triggers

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
    }

    // MARK: Launch and probe

    @MainActor
    private func launch(look: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_TAB"] = "t-strip-solo"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] = "attached"
        // The Mac's pane is taller and wider than the phone: the phone's claim sets the grid.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-tabs",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "200x90",
                                // 120 ms each way: the attach goes out after `identify`'s round trip
                                // with the first grid, and the settled grid (250 ms later) is asked
                                // while it is on its way. At 400 ms the attach left after the grid
                                // settled and carried it, so the race never ran.
                                "-cmux-mobile-mock-mac-latency-ms", "120",
                                "-cmux-mobile-mock-mac-theme", look,
                                "-cmux-edge-probe", "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore"]
        app.launch()
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 30), "the terminal page\n\(app.debugDescription)")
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

    @MainActor
    private func record(_ step: String, _ probe: [String: String], _ ok: Bool) {
        let line = "CMUX_FIRST_OPEN \(step) \(Self.describe(probe)): \(ok ? "ok" : "FAIL")"
        print(line)
        let attachment = XCTAttachment(string: line)
        attachment.name = "first-open-\(step).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "first-open-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
