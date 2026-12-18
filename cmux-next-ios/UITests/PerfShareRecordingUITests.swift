import XCTest

/// Settings > Developer > Performance > Share Recording (DEBUG and Demo builds): while the
/// Performance Monitor runs, its recording (samples, and every hold of the main thread with its
/// stack) leaves the phone as a file through the share sheet. Aziz, 2026-12-14, on a hitch in his
/// own Chief conversation that no simulator reproduced: the monitor's numbers were readable only
/// in a browser on a Mac, open on the phone's address while the app was in front.
final class PerfShareRecordingUITests: XCTestCase {
    private var app: XCUIApplication?

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testShareRecordingShowsWhileTheMonitorRuns() throws {
        defer { app?.terminate() }
        for look in ["light", "dark"] {
            let app = launch(look)
            let monitor = app.switches["settings.perf.monitor"]
            XCTAssertTrue(monitor.waitForExistence(timeout: 20), "\(look): Settings > Developer > Performance did not open")
            let share = app.buttons["settings.perf.share"]
            if (monitor.value as? String) != "1" {
                XCTAssertFalse(share.exists, "\(look): Share Recording shows with the monitor off, when there is nothing to share")
                shot("perf-monitor-off-\(look)")
                flip(monitor)
            }
            XCTAssertTrue(share.waitForExistence(timeout: 10), "\(look): no Share Recording row while the monitor runs")
            XCTAssertTrue(share.isHittable, "\(look): Share Recording is not on screen")
            // A few of the monitor's seconds, so the recording holds samples.
            Thread.sleep(forTimeInterval: 3)
            shot("perf-monitor-on-\(look)")
            share.tap()
            Thread.sleep(forTimeInterval: 4)
            shot("perf-share-sheet-\(look)")
            app.terminate()
        }
        // The monitor is off by default: leave it so for whatever runs next on this simulator.
        let app = launch("light")
        let monitor = app.switches["settings.perf.monitor"]
        XCTAssertTrue(monitor.waitForExistence(timeout: 20))
        if (monitor.value as? String) == "1" { flip(monitor) }
        XCTAssertTrue(app.buttons["settings.perf.share"].waitForNonExistence(timeout: 10), "Share Recording stayed after the monitor was turned off")
    }

    /// A switch in a list row: the tap goes to the switch itself, at the row's trailing edge.
    @MainActor
    private func flip(_ toggle: XCUIElement) {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "settings",
                                // The app's own Appearance setting wins over the device's.
                                "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-settings-page", "performance"]
        app.launch()
        self.app = app
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 3), app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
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
