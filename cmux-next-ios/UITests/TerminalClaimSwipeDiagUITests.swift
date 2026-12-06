import XCTest

/// DIAG (not for merge): repeats the swipe to the next terminal tab and back, and records the
/// claim state of every page, the session behind it and the mock Mac's viewers after each.
final class TerminalClaimSwipeDiagUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testSwipeLoopAfterOverviewSteps() throws {
        let app = launch()
        record(app, "open")
        zoomOut(app, hold: 0.3)
        for hold in [0.9, 1.1, 1.3, 2.5, 2.5] { zoomOut(app, hold: hold) }
        zoomOut(app, hold: 1.2)
        zoomOut(app, hold: 1.2)
        raiseKeyboard(app)
        zoomOut(app, hold: 2.5)
        raiseKeyboard(app)
        zoomOut(app, hold: 1.1)
        raiseKeyboard(app)
        lowerKeyboard(app)
        record(app, "before-loop")
        loop(app, times: 10)
    }

    @MainActor func testSwipeLoopFromLaunch() throws {
        let app = launch()
        record(app, "open")
        loop(app, times: 12)
    }

    @MainActor
    private func loop(_ app: XCUIApplication, times: Int) {
        var bad = 0
        for i in 0..<times {
            page(app, forward: true)
            pause(2.5)
            record(app, "i\(i)-at-next")
            page(app, forward: false)
            pause(0.6)
            record(app, "i\(i)-back-0.6s")
            let ok = waitProbe(app, timeout: 6) { good($0) }
            record(app, "i\(i)-back-\(ok ? "ok" : "FAIL")")
            if !ok {
                bad += 1
                shot(app, "i\(i)-fail")
                pause(9)
                record(app, "i\(i)-fail-plus-9s")
                zoomOut(app, hold: 2.5)
                let healed = waitProbe(app, timeout: 6) { good($0) }
                record(app, "i\(i)-after-overview-\(healed ? "ok" : "FAIL")")
            }
        }
        XCTAssertEqual(bad, 0, "\(bad) of \(times) swipes back left the Mac's PTY without the phone's claim")
    }

    private func good(_ probe: [String: String]) -> Bool {
        guard let phone = probe["termPhone"]?.split(separator: "x").first.flatMap({ Int($0) }),
              let pty = probe["macPTY"]?.split(separator: "x").first.flatMap({ Int($0) }) else { return false }
        return pty == phone
    }

    // MARK: Triggers (TerminalNarrowGridUITests')

    @MainActor
    private func zoomOut(_ app: XCUIApplication, hold: TimeInterval) {
        let tabs = tabsButton(app)
        guard tabs.waitForExistence(timeout: 10) else { return XCTFail("no Tabs button") }
        tabs.tap()
        guard app.buttons["tabs.overview.done"].waitForExistence(timeout: 8) else { return XCTFail("the grid did not open") }
        pause(hold)
        let done = app.buttons["tabs.overview.done"]
        guard done.waitForExistence(timeout: 5) else { return }
        let frame = done.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.maxX - 24, dy: frame.midY)).tap()
        let deadline = Date().addingTimeInterval(8)
        while done.exists, Date() < deadline { pause(0.1) }
        pause(0.6)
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

    @MainActor
    private func lowerKeyboard(_ app: XCUIApplication) {
        let key = app.descendants(matching: .any)["terminal.key.keyboard"]
        if key.exists { key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        let deadline = Date().addingTimeInterval(5)
        while app.keyboards.count > 0, Date() < deadline { pause(0.2) }
        pause(0.5)
    }

    @MainActor
    private func page(_ app: XCUIApplication, forward: Bool) {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 5) else { return XCTFail("no tab strip") }
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: forward ? -150 : 150, dy: 0)),
                     withVelocity: 300, thenHoldForDuration: 0.3)
        pause(1.0)
    }

    // MARK: Launch and probe

    @MainActor
    private func launch() -> XCUIApplication {
        XCUIDevice.shared.appearance = .dark
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_TAB"] = "t-strip-solo"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] = "attached"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-tabs",
                                "-cmuxMobile.settings.appearance", "dark", "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                                "-cmux-mobile-mock-mac-script", "", "-cmux-mobile-mock-mac-theme", "dark",
                                "-cmux-edge-probe", "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore"]
        app.launch()
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 30), "the terminal page")
        _ = waitProbe(app, timeout: 20) { $0["macPTY"] != nil && $0["termMirror"] != nil }
        pause(1.0)
        return app
    }

    @MainActor
    private func tabsButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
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

    @MainActor
    private func probeLine(_ app: XCUIApplication) -> String {
        let element = app.descendants(matching: .any)["edge.probe"]
        guard element.exists, let value = element.value as? String else { return "" }
        return value
    }

    @MainActor
    private func probe(_ app: XCUIApplication) -> [String: String] {
        var out: [String: String] = [:]
        for pair in probeLine(app).split(separator: " ") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { out[String(parts[0])] = String(parts[1]) }
        }
        return out
    }

    @MainActor
    private func record(_ app: XCUIApplication, _ step: String) {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let stripValue = (strip.exists ? strip.value as? String : nil) ?? "-"
        let line = "CMUX_DIAG \(step) strip=[\(stripValue)] probe=[\(probeLine(app))]"
        print(line)
        let attachment = XCTAttachment(string: line)
        attachment.name = "diag-\(step).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "diag-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
