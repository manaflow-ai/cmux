import XCTest

/// Every in-app state of a Chief call: placed, active, muted, held, resumed, ended, and answered after
/// a waiting agent made Chief call, light and dark. The Realtime connection is the DEBUG scripted link
/// (no key, no network) and `SimulatorCallProvider` answers for the call system, which a Simulator
/// can't host: ringing, the Lock Screen and the Dynamic Island are checked on an iPhone.
/// Each frame is an attachment named `callkit-<state>-<appearance>`.
final class ChiefCallKitUITests: XCTestCase {
    @MainActor private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testOutgoingLight() { outgoing(.light) }
    @MainActor func testOutgoingDark() { outgoing(.dark) }
    @MainActor func testHeldLight() { held(.light) }
    @MainActor func testHeldDark() { held(.dark) }
    @MainActor func testIncomingLight() { incoming(.light) }
    @MainActor func testIncomingDark() { incoming(.dark) }

    /// Call from the Chief's info page: in the app, then the Dynamic Island and the Lock Screen.
    @MainActor private func outgoing(_ look: XCUIDevice.Appearance) {
        let app = launch("call-scope", look)
        defer { app.terminate() }
        let call = app.buttons["chief.settings.call"].firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 30), app.debugDescription)
        call.tap()
        allowMicrophone()
        XCTAssertTrue(app.buttons["Minimize Call"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        capture("outgoing-connecting", look)
        XCTAssertTrue(app.descendants(matching: .any)["chief.call.elapsed"].firstMatch.waitForExistence(timeout: 15))
        sleep(4)
        capture("active-app", look)
        app.buttons["chief.call.mute"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == 'chief.call.mute' AND value == 'On'")).firstMatch
            .waitForExistence(timeout: 5), "mute goes through the call system and back")
        capture("muted-app", look)
        let end = app.buttons["chief.call.end"].firstMatch
        XCTAssertTrue(end.waitForExistence(timeout: 10), "the call is still up\n\(app.debugDescription)")
        end.tap()
        XCTAssertTrue(app.buttons["chief.call.done"].firstMatch.waitForExistence(timeout: 5))
        capture("ended-app", look)
    }

    /// The system puts the call on hold (as a second phone call does); Resume takes it off.
    @MainActor private func held(_ look: XCUIDevice.Appearance) {
        let app = launch("call-held", look)
        defer { app.terminate() }
        let call = app.buttons["chief.settings.call"].firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 30), app.debugDescription)
        call.tap()
        allowMicrophone()
        let onHold = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'On hold'")).firstMatch
        XCTAssertTrue(onHold.waitForExistence(timeout: 30), app.debugDescription)
        capture("held-app", look)
        app.buttons["chief.call.resume"].firstMatch.tap()
        XCTAssertTrue(onHold.waitForNonExistence(timeout: 5), "Resume takes the call off hold")
        XCTAssertTrue(app.buttons["chief.call.end"].firstMatch.exists, "and is still up")
        capture("resumed-app", look)
    }

    /// An agent starts waiting while cmux is in the background: Chief calls, and the answered call
    /// is up, about that agent, when the person comes back to the app.
    @MainActor private func incoming(_ look: XCUIDevice.Appearance) {
        let app = launch("call-incoming", look, wait: 7)
        defer { app.terminate() }
        allowMicrophone()
        XCUIDevice.shared.press(.home)
        sleep(14)
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["chief.call.elapsed"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        capture("answered-app", look)
    }

    @MainActor private func launch(_ demo: String, _ look: XCUIDevice.Appearance, wait: Int = 0) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CALL_DEMO"] = "hold"
        app.launchEnvironment["CMUX_MOBILE_CALL_WAIT"] = String(wait)
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", demo,
                                "-devswitch.features.chiefCalls", "on", "-chiefCall.callsWhenNeeded", "YES"]
        app.launch()
        return app
    }

    @MainActor private func allowMicrophone() {
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: 4) { allow.tap() }
    }

    @MainActor private func capture(_ state: String, _ look: XCUIDevice.Appearance) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "callkit-\(state)-\(look == .dark ? "dark" : "light")"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
