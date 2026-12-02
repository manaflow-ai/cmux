import XCTest

/// Agent Alarms when the person says no to iOS's alarm prompt (verify/agent-alarms.md): the
/// switch stays off, permission reads Off with a way to iOS Settings, and a push that would
/// ring rings nothing. On a fresh simulator it answers iOS's prompt with Don't Allow; after
/// `AgentAlarmsCaptureUITests` allowed (iOS asks only once per install) it launches with
/// `CMUX_MOBILE_DEV_AGENT_ALARM_AUTH=denied`, which reads AlarmKit as denied in DEBUG builds.
final class AgentAlarmsDeniedCaptureUITests: XCTestCase {
    @MainActor var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    @MainActor
    func testAgentAlarmsDenied() throws {
        XCUIDevice.shared.orientation = .portrait
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let name = appearance == .dark ? "dark" : "light"
            var app = launch(name, forceDenied: false)
            var enabled = app.switches["settings.agentAlarms.enabled"].firstMatch
            XCTAssertTrue(enabled.waitForExistence(timeout: 30))
            if !app.staticTexts["Not asked"].exists {
                // Another suite on this simulator already answered iOS's prompt (it asks only once
                // per install): read AlarmKit as denied (DEBUG override) to draw the same page.
                app.terminate()
                app = launch(name, forceDenied: true)
                enabled = app.switches["settings.agentAlarms.enabled"].firstMatch
                XCTAssertTrue(enabled.waitForExistence(timeout: 30))
            }
            enabled.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            let deny = springboard.alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Don")).firstMatch
            if deny.waitForExistence(timeout: 10) {
                shot("01-permission-prompt-\(name)")
                deny.tap()
            }
            XCTAssertTrue(app.staticTexts["Off"].waitForExistence(timeout: 10), "permission reads Off")
            XCTAssertEqual(enabled.value as? String, "0", "the switch stays off")
            shot("02-denied-\(name)")
            app.swipeUp()
            shot("03-denied-triggers-dimmed-\(name)")
            app.terminate()
        }
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    private func launch(_ appearance: String, forceDenied: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if forceDenied { app.launchEnvironment["CMUX_MOBILE_DEV_AGENT_ALARM_AUTH"] = "denied" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmux-mobile-settings-page", "agentAlarms",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        return app
    }

    @MainActor
    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
