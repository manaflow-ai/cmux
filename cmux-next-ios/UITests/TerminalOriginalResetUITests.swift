import XCTest

/// A phone that stored Fit to Phone Off while projection was the default opens the terminal on
/// the original literal Mac mirror after this build's one-time reset (Leo, 2026-11-30: "we can
/// just put beack all the beahviour that wee switched"). TerminalFitToPhoneUITests'
/// `projection-keyboard-down` shot is the same stored Off as NIGHTLY shows it.
final class TerminalOriginalResetUITests: XCTestCase {
    @MainActor
    func testProjectionEraPhoneOpensOnTheLiteralMirror() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments = ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-fit",
                               "-cmux-mobile-seed-projection-era"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        let fit = app.buttons["terminal.fitToPhone"]
        XCTAssertTrue(fit.waitForExistence(timeout: 30))
        expectSelected(fit, true)
        capture("projection-era-phone-after-reset")

        // A choice made after the reset stays across a relaunch.
        fit.tap()
        expectSelected(fit, false)
        app.terminate()
        app.launchArguments.removeAll { $0 == "-cmux-mobile-seed-projection-era" }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(fit.waitForExistence(timeout: 30))
        expectSelected(fit, false)
        capture("choice-after-reset-survives-relaunch")
    }

    @MainActor private func expectSelected(_ button: XCUIElement, _ selected: Bool) {
        let predicate = NSPredicate(format: "selected == %@", NSNumber(value: selected))
        let wait = XCTNSPredicateExpectation(predicate: predicate, object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 10), .completed)
    }

    @MainActor private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
