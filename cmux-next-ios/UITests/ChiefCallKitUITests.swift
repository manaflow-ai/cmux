import XCTest

/// Chief calls in the phone's own call system (CallKit): placed from the app, rung by a waiting
/// agent, answered, held, ended and locked, light and dark. The Realtime connection is the DEBUG
/// scripted link (no key, no network); the call system, the rules and the screens are the real ones.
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
    @MainActor func testIncomingLockedLight() { incomingLocked(.light) }
    @MainActor func testIncomingLockedDark() { incomingLocked(.dark) }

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
        XCUIDevice.shared.press(.home)
        sleep(2)
        capture("island-compact", look)
        expandIsland()
        capture("island-expanded", look)
        XCUIDevice.shared.press(.home)
        lockAndWake()
        capture("active-locked", look)
        unlock()
        app.activate()
        let end = app.buttons["chief.call.end"].firstMatch
        XCTAssertTrue(end.waitForExistence(timeout: 10), "the call is still up\n\(app.debugDescription)")
        end.tap()
        XCTAssertTrue(app.buttons["chief.call.done"].firstMatch.waitForExistence(timeout: 5))
        capture("ended-app", look)
    }

    /// The system puts the call on hold (as a second phone call does) and takes it off again.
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
        XCUIDevice.shared.press(.home)
        sleep(2)
        expandIsland()
        capture("held-island", look)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(onHold.waitForNonExistence(timeout: 30), "the call comes back from hold")
        XCTAssertTrue(app.buttons["chief.call.end"].firstMatch.exists, "and is still up")
        capture("resumed-app", look)
    }

    /// An agent starts waiting while cmux is in the background: Chief rings; answer it.
    @MainActor private func incoming(_ look: XCUIDevice.Appearance) {
        let app = launch("call-incoming", look, wait: 7)
        defer { app.terminate() }
        allowMicrophone()
        XCUIDevice.shared.press(.home)
        let answer = ringing()
        capture("incoming-banner", look)
        answer.tap()
        sleep(4)
        capture("answered", look)
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["chief.call.elapsed"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        capture("answered-app", look)
    }

    @MainActor private func incomingLocked(_ look: XCUIDevice.Appearance) {
        let app = launch("call-incoming", look, wait: 9)
        defer { app.terminate() }
        allowMicrophone()
        XCUIDevice.shared.press(.home)
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(9)
        capture("incoming-locked", look)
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

    @MainActor private func ringing() -> XCUIElement {
        let named = NSPredicate(format: "label IN {'Answer', 'Accept', 'Answer call'}")
        let answer = springboard.descendants(matching: .any).matching(named).firstMatch
        let rang = answer.waitForExistence(timeout: 20)
        if !rang { capture("no-ring", .unspecified) }
        XCTAssertTrue(rang, "the phone rings\n\(springboard.debugDescription)")
        return answer
    }

    @MainActor private func expandIsland() {
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.025)).press(forDuration: 1.2)
        sleep(2)
    }

    @MainActor private func lockAndWake() {
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)
    }

    @MainActor private func unlock() {
        XCUIDevice.shared.press(.home)
        sleep(1)
        springboard.swipeUp()
        sleep(1)
    }

    @MainActor private func capture(_ state: String, _ look: XCUIDevice.Appearance) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "callkit-\(state)-\(look == .dark ? "dark" : "light")"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
