import XCTest

/// Throwaway (not for merge): the NIGHTLY terminal tab, keyboard down, as the before-shot for cmux#56081.
final class FitBaselineShotUITests: XCTestCase {
    @MainActor
    func testTerminalTabKeyboardDownBaseline() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments = ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()
        defer { app.terminate() }
        _ = app.textViews["terminal.composer.field"].waitForExistence(timeout: 30)
        Thread.sleep(forTimeInterval: 3)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "nightly-before"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
