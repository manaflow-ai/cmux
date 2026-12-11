import XCTest

/// The paged strip's New Tab "+" never leaves the strip (Aziz, 2026-12-09: "The + button in
/// horizontal tabs often disappears when the connection isn't active ... We shouldn't hide the +
/// button in those cases. If the user tries to make a new tab when [the app] physically can't, we
/// show a toast"). The mock Mac's link is set per state (`CMUX_MOBILE_MOCK_LINK` at launch, then
/// `MockStripMac`'s `link-*` actions):
///
/// - Reconnecting, offline, not connected, loading, signed out: the "+" is in the strip where it
///   always is, and a tap on it shows that state's toast and makes no tab.
/// - Connected again: a tap opens the New Tab menu and New Terminal makes a tab.
///
/// Light and dark; run with `video`:
///
///     scripts/ci/cmux-next-ios-sim.sh test ui=TabPlusAlwaysUITests video
final class TabPlusAlwaysUITests: XCTestCase {
    override func setUp() {
        // Every state is a screenshot: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testPlusStaysLight() { run("light") }
    @MainActor func testPlusStaysDark() { run("dark") }

    /// Each state that makes no tab, the words its toast must say.
    static let states: [(state: String, says: String)] = [
        ("reconnecting", "Reconnecting"),
        ("offline", "is offline"),
        ("not-connected", "Not connected to"),
        ("loading", "still loading this workspace"),
        ("signed-out", "Sign in again"),
    ]

    @MainActor
    private func run(_ a: String) {
        let app = open(a, link: "reconnecting")
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 15) else {
            XCTFail("\(a): the strip\n\(app.debugDescription)")
            return
        }
        pause(1.2)
        for (n, entry) in Self.states.enumerated() {
            if n > 0 { link(entry.state) }
            pause(0.6)
            let name = "\(a)-\(n + 1)-\(entry.state)"
            let tabsBefore = tabCount(strip)
            guard let plus = plusFrame(app, strip, name) else { continue }
            shot(app, "\(name)-a-plus-shown")
            tap(app, plus)
            let toast = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", entry.says)).firstMatch
            XCTAssertTrue(toast.waitForExistence(timeout: 4), "\(name): a tap on + says why (\(entry.says))\n\(app.debugDescription)")
            pause(0.5)
            shot(app, "\(name)-b-toast")
            attachNote("\(name)-toast", toast.exists ? toast.label : "-")
            XCTAssertFalse(app.descendants(matching: .any)["tabs.newTabMenu"].exists, "\(name): no New Tab menu while no tab can be made")
            XCTAssertEqual(tabCount(strip), tabsBefore, "\(name): no tab is made: \(value(strip))")
            // The toast goes before the next state's tap.
            dismissToast(app, toast)
        }

        // Connected: + still makes a tab.
        link("up")
        pause(0.8)
        let name = "\(a)-6-connected"
        let tabsBefore = tabCount(strip)
        guard let plus = plusFrame(app, strip, name) else { return }
        shot(app, "\(name)-a-plus-shown")
        tap(app, plus)
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 4), "\(name): a tap on + opens the New Tab menu: \(value(strip))")
        pause(0.6)
        shot(app, "\(name)-b-menu")
        let terminal = app.descendants(matching: .any)["tabs.newTabMenu.terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 3), "\(name): New Terminal in the menu\n\(app.debugDescription)")
        if terminal.exists { terminal.tap() }
        pause(2.0)
        shot(app, "\(name)-c-new-tab")
        if let before = tabsBefore, let after = tabCount(strip) {
            XCTAssertEqual(after, before + 1, "\(name): New Terminal made a tab: \(value(strip))")
        } else {
            XCTFail("\(name): the strip's count: \(value(strip))")
        }
        app.terminate()
    }

    /// The New Tab chip's frame, checked inside the strip: the "+" is where a person taps it.
    @MainActor
    private func plusFrame(_ app: XCUIApplication, _ strip: XCUIElement, _ name: String) -> CGRect? {
        let chip = app.descendants(matching: .any)["tabs.strip.new"]
        guard chip.waitForExistence(timeout: 4) else {
            shot(app, "\(name)-x-plus-missing")
            XCTFail("\(name): the + is missing from the strip: \(value(strip))\n\(app.debugDescription)")
            return nil
        }
        let s = strip.frame, c = chip.frame
        XCTAssertLessThanOrEqual(c.minX + 34, s.maxX, "\(name): the + is inside the strip: chip \(c), strip \(s)")
        XCTAssertGreaterThanOrEqual(c.minX, s.minX, "\(name): the + is inside the strip: chip \(c), strip \(s)")
        attachNote("\(name)-frames", "strip \(s); New Tab \(c); \(value(strip))")
        return c
    }

    @MainActor
    private func tap(_ app: XCUIApplication, _ chip: CGRect) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: chip.minX + 25, dy: chip.midY)).tap()
    }

    /// Waits the toast out (at most 12 s, `ToastDismissal.lifetime`). Never a tap on it: it sits over
    /// the strip, and a tap as it fades lands on the current tab's chip and opens its menu, which
    /// then takes the next tap on +.
    @MainActor
    private func dismissToast(_ app: XCUIApplication, _ toast: XCUIElement) {
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: toast)], timeout: 14), .completed,
                       "the toast goes by itself")
        pause(0.8)
    }

    @MainActor
    private func open(_ appearance: String, link: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "3"
        app.launchEnvironment["CMUX_MOBILE_MOCK_LINK"] = link
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    /// The mock Mac's link as (+) sees it (`MockStripMac`).
    private func link(_ state: String) {
        print("CMUX_PLUS_LINK \(state) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("com.cmux.mock.strip.link-\(state)" as CFString), nil, nil, true)
    }

    @MainActor
    private func value(_ strip: XCUIElement) -> String { strip.value as? String ?? "-" }

    /// The tabs in the row, New Tab not counted ("... centered 0 of 4; ..." is 3 tabs and New Tab).
    @MainActor
    private func tabCount(_ strip: XCUIElement) -> Int? {
        let value = value(strip)
        guard let range = value.range(of: #" of (\d+)"#, options: .regularExpression),
              let all = Int(value[range].dropFirst(4)) else { return nil }
        return all - 1
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("CMUX_PLUS_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "plus-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    @MainActor
    private func attachNote(_ name: String, _ text: String) {
        print("CMUX_PLUS \(name) \(text)")
        let a = XCTAttachment(string: text)
        a.name = "plus-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
