import XCTest

/// Every Live Activity state on the Lock Screen and in the Dynamic Island, light and dark, from the
/// DEBUG demo (`CMUX_MOBILE_LIVE_ACTIVITY_DEMO`, MacActivityDemo): the compact island with the app in
/// the background, the expanded island (a long press on it), Notification Center (the Lock Screen
/// presentation) and the locked phone. Each frame is an attachment named
/// `live-activity-<surface>-<appearance>-<fixture>`. Needs a simulator with a Dynamic Island.
final class LiveActivityTourUITests: XCTestCase {
    @MainActor private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    static let fixtures = ["working", "workingMany", "chiefTask", "permission", "question", "questionNoOptions",
                           "severalWaiting", "done", "failed", "previewsOff", "fromService"]

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        super.tearDown()
    }

    @MainActor
    func testTourEveryState() throws {
        let only = ProcessInfo.processInfo.environment["LIVE_ACTIVITY_TOUR_ONLY"].map { $0.split(separator: ",").map(String.init) }
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let app = launch(demo: "end", appearance: appearance)
            capture("app-empty", appearance)
            XCUIDevice.shared.press(.home)
            sleep(2)
            capture("island-empty", appearance)
            for fixture in Self.fixtures where only?.contains(fixture) ?? true {
                app.terminate()
                _ = launch(demo: fixture, appearance: appearance)
                sleep(3)
                XCUIDevice.shared.press(.home)
                sleep(3)
                capture("island-compact-\(fixture)", appearance)
                expandIsland()
                capture("island-expanded-\(fixture)", appearance)
                XCUIDevice.shared.press(.home)
                sleep(1)
                openNotificationCenter()
                acceptLiveActivitiesPrompt(appearance)
                capture("lock-\(fixture)", appearance)
                closeNotificationCenter()
            }
            // Several Macs: the island's minimal presentation beside the leading one, and the stack.
            app.terminate()
            _ = launch(demo: "all", appearance: appearance)
            sleep(4)
            XCUIDevice.shared.press(.home)
            sleep(3)
            capture("island-compact-several", appearance)
            // iOS draws the minimal presentation only beside another app's activity: a Clock timer.
            if startClockTimer() {
                XCUIDevice.shared.press(.home)
                sleep(3)
                capture("island-minimal-beside-timer", appearance)
                stopClockTimer()
            }
            openNotificationCenter()
            capture("lock-several", appearance)
            closeNotificationCenter()
            // Offline: nothing updated it, so iOS marks it stale.
            app.open(URL(string: "cmux-dev://live-activity?fixture=stale")!)
            sleep(5)
            XCUIDevice.shared.press(.home)
            sleep(2)
            openNotificationCenter()
            capture("lock-stale", appearance)
            closeNotificationCenter()
            // The locked phone itself.
            lockAndWake()
            capture("locked-several", appearance)
            unlock()
            app.terminate()
            _ = launch(demo: "end", appearance: appearance)
            app.terminate()
        }
    }

    @MainActor
    private func launch(demo: String, appearance: XCUIDevice.Appearance) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", appearance == .dark ? "dark" : "light"]
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIVE_ACTIVITY_DEMO"] = demo
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 15)
        return app
    }

    /// A long press on the island (top center) opens its expanded presentation.
    @MainActor
    private func expandIsland() {
        let island = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.025))
        island.press(forDuration: 1.2)
        sleep(2)
    }

    /// Notification Center shows Live Activities as the Lock Screen does.
    @MainActor
    private func openNotificationCenter() {
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.002))
        let middle = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.6))
        top.press(forDuration: 0.1, thenDragTo: middle)
        sleep(2)
    }

    @MainActor
    private func closeNotificationCenter() {
        XCUIDevice.shared.press(.home)
        sleep(1)
    }

    /// The simulator's side button: locks; the home button then wakes it to the Lock Screen.
    @MainActor
    private func lockAndWake() {
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)
    }

    @MainActor
    private func unlock() {
        XCUIDevice.shared.press(.home)
        sleep(2)
    }

    /// The first activity brings iOS's own "Allow Live Activities from …?" under it: captured once
    /// (what a person sees the first time), then allowed. Its Allow is the lowest "Allow" on screen
    /// (the activity's own Allow button sits above it).
    @MainActor
    private func acceptLiveActivitiesPrompt(_ appearance: XCUIDevice.Appearance) {
        let prompt = springboard.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Allow Live Activities")).firstMatch
        guard prompt.exists else { return }
        capture("lock-first-run-prompt", appearance)
        let allows = springboard.buttons.matching(identifier: "Allow").allElementsBoundByIndex
        allows.max { $0.frame.minY < $1.frame.minY }?.tap()
        sleep(2)
    }

    @MainActor
    private func startClockTimer() -> Bool {
        let clock = XCUIApplication(bundleIdentifier: "com.apple.mobiletimer")
        clock.launch()
        let timers = clock.buttons["Timers"].firstMatch
        guard timers.waitForExistence(timeout: 8) else { return false }
        timers.tap()
        let start = clock.buttons["Start"].firstMatch
        guard start.waitForExistence(timeout: 5) else { return false }
        start.tap()
        sleep(1)
        return true
    }

    @MainActor
    private func stopClockTimer() {
        let clock = XCUIApplication(bundleIdentifier: "com.apple.mobiletimer")
        clock.activate()
        let cancel = clock.buttons["Cancel"].firstMatch
        if cancel.waitForExistence(timeout: 5) { cancel.tap() }
        clock.terminate()
    }

    @MainActor
    private func capture(_ name: String, _ appearance: XCUIDevice.Appearance) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "live-activity-\(name)-\(appearance == .dark ? "dark" : "light")"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
