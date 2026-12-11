import XCTest

/// Settings → Terminal → Predictive echo is off by default (Aziz, 2026-12-04: "turn predictive echo
/// off by default"), and the switch stays: the person can turn it on, and it stays on after a
/// relaunch (the one-time reset of a stored "on" from the old default runs only once).
///
/// `cmux-next-ios-sim.sh test ui=PredictiveEchoDefaultUITests video`: each state is attached in
/// light and dark (`predictive-echo~~<state>~~<look>`).
final class PredictiveEchoDefaultUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    private enum Look: String, CaseIterable {
        case light, dark
    }

    @MainActor
    private func launch(_ look: Look) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == .dark ? .dark : .light
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-settings-page", "terminal",
                                "-cmuxMobile.settings.appearance", look.rawValue]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor
    private func toggle(_ app: XCUIApplication) -> XCUIElement {
        let row = app.switches["settings.predictiveEcho"]
        guard row.waitForExistence(timeout: 20) else { return row }
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        return row
    }

    /// The switch itself, at the row's trailing edge (a tap on the label does not flip a List toggle).
    @MainActor
    private func flip(_ toggle: XCUIElement) {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }

    private func isOn(_ toggle: XCUIElement) -> Bool {
        (toggle.value as? String) == "1"
    }

    @MainActor
    private func attach(_ state: String, _ look: Look) {
        pause(0.8)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "predictive-echo~~\(state)~~\(look.rawValue)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testOffByDefaultAndTurnedOnStaysOn() {
        for look in Look.allCases {
            var app = launch(look)
            var row = toggle(app)
            XCTAssertTrue(row.exists, "the Predictive echo row (\(look))\n\(app.debugDescription)")
            XCTAssertFalse(isOn(row), "Predictive echo is on by default (\(look)): value \(String(describing: row.value))")
            attach("default-off", look)

            // The switch stays: on is the person's choice, and it survives a relaunch.
            flip(row)
            pause(1)
            XCTAssertTrue(isOn(row), "Predictive echo did not turn on (\(look))")
            attach("turned-on", look)
            app.terminate()

            app = launch(look)
            row = toggle(app)
            XCTAssertTrue(row.exists, "the Predictive echo row after a relaunch (\(look))")
            XCTAssertTrue(isOn(row), "Predictive echo turned on went back off after a relaunch (\(look))")
            attach("on-after-relaunch", look)

            // Back off, so the next look (and the next run on this iPhone) starts from the default.
            flip(row)
            pause(1)
            XCTAssertFalse(isOn(row), "Predictive echo did not turn back off (\(look))")
            app.terminate()
        }
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }
}
