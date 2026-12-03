import XCTest

/// I20 (Aziz, 2026-12-03): "I briefly get a Shell ended banner in the middle of opening a workspace
/// focused on a terminal." The `shell-open-*` demos open a terminal-focused workspace while the
/// Mac's trees arrive (DemoDriver+ShellOpen): its terminal parked by the Mac's lazy start, then
/// starting, then running. "The shell ended." must never show while it opens, in any sample. A
/// shell that truly ended (`shell-ended`) still shows it with Restart Shell Here.
final class ShellEndedOverlayUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testWarmSwitchToAParkedTerminalNeverShowsShellEnded() {
        neverShowsShellEnded(demo: "shell-open-parked", seconds: 8)
    }

    @MainActor func testColdLaunchFromLastKnownRowsNeverShowsShellEnded() {
        neverShowsShellEnded(demo: "shell-open-cold", seconds: 10)
    }

    @MainActor func testSlowAttachNeverShowsShellEnded() {
        neverShowsShellEnded(demo: "shell-open-slow", seconds: 13)
    }

    @MainActor func testATrulyEndedShellShowsTheOverlay() {
        for dark in [false, true] {
            let app = launch("shell-ended", dark: dark)
            let ended = app.staticTexts["The shell ended."].firstMatch
            let terminal = app.buttons["terminal.key.control"].firstMatch
            XCTAssertTrue(terminal.waitForExistence(timeout: 20), "the terminal page opened")
            attach(app, "ended-\(dark ? "dark" : "light")-1-live")
            XCTAssertTrue(ended.waitForExistence(timeout: 15), "a shell that ended shows the overlay")
            XCTAssertTrue(app.buttons["Restart Shell Here"].firstMatch.exists, "with Restart Shell Here")
            attach(app, "ended-\(dark ? "dark" : "light")-2-overlay")
            app.terminate()
        }
    }

    @MainActor private func launch(_ demo: String, dark: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", demo]
        app.launch()
        return app
    }

    /// Samples the screen for `seconds` from launch, as fast as the accessibility tree answers:
    /// "The shell ended." in no sample, and the terminal page on screen at the end.
    @MainActor private func neverShowsShellEnded(demo: String, seconds: TimeInterval) {
        let app = launch(demo)
        defer { app.terminate() }
        let ended = app.staticTexts["The shell ended."].firstMatch
        let terminal = app.buttons["terminal.key.control"].firstMatch
        let deadline = Date().addingTimeInterval(seconds)
        var samples = 0
        var opened = false
        while Date() < deadline {
            samples += 1
            if ended.exists {
                attach(app, "FAIL-\(demo)-shell-ended")
                XCTFail("\(demo): \"The shell ended.\" showed while the workspace opened (sample \(samples))")
                return
            }
            if !opened, terminal.exists {
                opened = true
                attach(app, "\(demo)-1-opening")
            }
        }
        XCTAssertTrue(opened, "\(demo): the terminal page opened")
        XCTAssertFalse(app.buttons["Restart Shell Here"].firstMatch.exists)
        attach(app, "\(demo)-2-live")
        print("ShellEndedOverlayUITests \(demo): \(samples) samples, no overlay")
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
