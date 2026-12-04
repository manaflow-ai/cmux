import XCTest

/// The Feed is hidden (`FeedGate`) unless a DEV build's `features.feed` switch is on; Release builds
/// ignore the switch and always hide it. With it hidden the tab bar is Home, Workspaces, Settings,
/// with no gap; a launch or a saved tab on the Feed opens Home; a tapped notification that would
/// have shown the Feed opens Home. With the switch on everything is as before. Each case is
/// captured in light and in dark (attachments `<case>-<off|on>-<light|dark>`).
final class FeedHiddenUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: Tab bar

    @MainActor func testTabBarHiddenLight() throws { try tabBar(on: false, .light) }
    @MainActor func testTabBarHiddenDark() throws { try tabBar(on: false, .dark) }
    @MainActor func testTabBarSwitchOnLight() throws { try tabBar(on: true, .light) }
    @MainActor func testTabBarSwitchOnDark() throws { try tabBar(on: true, .dark) }

    @MainActor
    private func tabBar(on: Bool, _ appearance: XCUIDevice.Appearance) throws {
        let app = launch(switchOn: on, appearance: appearance, arguments: ["-cmux-mobile-tab", "home", "-cmux-mobile-no-restore"])
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 30), "the shell's tab bar shows")
        sleep(2)
        attach(app, "tabbar-\(Self.name(on, appearance))")
        let titles = on ? ["Home", "Workspaces", "Feed", "Settings"] : ["Home", "Workspaces", "Settings"]
        XCTAssertEqual(bar.buttons["Feed"].exists, on, "the Feed tab shows only with the switch on")
        // The intended order, left to right, and nothing else in the bar.
        let xs = titles.map { bar.buttons[$0].frame.midX }
        XCTAssertEqual(xs, xs.sorted(), "tabs in order \(titles)")
        XCTAssertEqual(bar.buttons.count, titles.count, "only \(titles) in the bar")
        // No gap: the tabs spread across the bar evenly.
        let gaps = zip(xs.dropFirst(), xs).map { $0 - $1 }
        if let lo = gaps.min(), let hi = gaps.max() { XCTAssertLessThan(hi - lo, 4, "even spacing, no hole where the Feed was: \(gaps)") }
    }

    // MARK: A launch or a saved tab on the Feed

    @MainActor func testLaunchTabFeedOpensHomeLight() throws { try launchOnFeed(.light) }
    @MainActor func testLaunchTabFeedOpensHomeDark() throws { try launchOnFeed(.dark) }

    /// `-cmux-mobile-tab feed` (a requested Feed) with the Feed hidden: Home.
    @MainActor
    private func launchOnFeed(_ appearance: XCUIDevice.Appearance) throws {
        let app = launch(switchOn: false, appearance: appearance, arguments: ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"])
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        sleep(2)
        attach(app, "launch-tab-feed-\(Self.name(false, appearance))")
        XCTAssertTrue(app.tabBars.buttons["Home"].isSelected, "Home, the first tab")
        XCTAssertFalse(app.navigationBars["Feed"].exists)
    }

    @MainActor func testSavedFeedTabOpensHomeLight() throws { try savedFeedTab(.light) }
    @MainActor func testSavedFeedTabOpensHomeDark() throws { try savedFeedTab(.dark) }

    /// Left on the Feed with the switch on (as a TestFlight build that had the Feed left it), then
    /// relaunched with it hidden and the launch restore on: Home, never a blank screen.
    @MainActor
    private func savedFeedTab(_ appearance: XCUIDevice.Appearance) throws {
        let first = launch(switchOn: true, appearance: appearance, arguments: ["-cmux-mobile-tab", "feed"])
        XCTAssertTrue(first.tabBars.firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(first.tabBars.buttons["Feed"].isSelected, "on the Feed before the relaunch")
        sleep(2)
        attach(first, "saved-feed-before-\(Self.name(true, appearance))")
        first.terminate()
        let app = launch(switchOn: false, appearance: appearance, arguments: [])
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        sleep(3)
        attach(app, "saved-feed-after-\(Self.name(false, appearance))")
        XCTAssertTrue(app.tabBars.buttons["Home"].isSelected, "the saved Feed tab opens Home")
        XCTAssertFalse(app.tabBars.buttons["Feed"].exists)
    }

    // MARK: A tapped notification that would show the Feed

    @MainActor func testFeedNotificationTapHiddenLight() throws { try notificationTap(on: false, .light) }
    @MainActor func testFeedNotificationTapHiddenDark() throws { try notificationTap(on: false, .dark) }
    @MainActor func testFeedNotificationTapSwitchOnLight() throws { try notificationTap(on: true, .light) }
    @MainActor func testFeedNotificationTapSwitchOnDark() throws { try notificationTap(on: true, .dark) }

    /// A finished turn on a Mac this phone has no screen for (its chat and workspace are unknown):
    /// the Feed with the switch on, Home with the Feed hidden.
    @MainActor
    private func notificationTap(on: Bool, _ appearance: XCUIDevice.Appearance) throws {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let app = launch(switchOn: on, appearance: appearance, arguments: ["-cmux-mobile-tab", "settings", "-cmux-mobile-no-restore"],
                         environment: ["CMUX_MOBILE_DEV_SERVICE_PUSH": Self.finishedPush()])
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: 10) { allow.tap() }
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(app.tabBars.buttons["Settings"].isSelected)
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.005))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)))
        sleep(2)
        let match = NSPredicate(format: "label CONTAINS[c] %@", "Feed Gate Proof")
        var cell = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").matching(match).firstMatch
        if !cell.waitForExistence(timeout: 8) {
            let stack = springboard.buttons.matching(identifier: "ListCell").matching(NSPredicate(format: "label != ''")).firstMatch
            if stack.exists { stack.tap(); sleep(2) }
            cell = springboard.buttons.matching(identifier: "ListCell").matching(match).firstMatch
        }
        attach(XCUIScreen.main.screenshot(), "notification-\(Self.name(on, appearance))")
        XCTAssertTrue(cell.waitForExistence(timeout: 6), "the notification is in Notification Center\n\(springboard.debugDescription)")
        cell.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "the tap opens the app")
        sleep(3)
        attach(app, "notification-tap-\(Self.name(on, appearance))")
        if on {
            XCTAssertTrue(app.tabBars.buttons["Feed"].isSelected, "with the switch on the tap shows the Feed")
        } else {
            XCTAssertFalse(app.tabBars.buttons["Feed"].exists)
            XCTAssertTrue(app.tabBars.buttons["Home"].isSelected, "with the Feed hidden the tap opens Home")
            XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Feed'")).firstMatch.exists,
                           "nothing names the hidden Feed")
        }
    }

    /// A finished turn from a Mac and session this phone does not list: nothing more exact than the Feed.
    static func finishedPush(now: Date = Date()) -> String {
        let payload: [String: Any] = [
            "v": 2, "mac": "9f1e2d3c4b5a69788796a5b4c3d2e1f0", "macName": "Feed Gate Proof", "kind": "completed",
            "eventId": "feed-gate-1", "agent": "Claude Code", "workspace": "Feed Gate Proof", "sessionId": "feed-gate-session",
            "title": "Finished", "postedAt": Int(now.timeIntervalSince1970),
        ]
        let body: [String: Any] = ["aps": ["category": "CMUX_MOBILE_COMPLETED", "mutable-content": 1], "cmuxMobile": payload]
        let data = try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Helpers

    @MainActor
    private func launch(switchOn: Bool, appearance: XCUIDevice.Appearance, arguments: [String],
                        environment: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        // The switch is stored at launch (DevSwitches.prepareAtLaunch): name it either way.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-devswitch.features.feed", switchOn ? "on" : "off"] + arguments
        app.launch()
        return app
    }

    static func name(_ on: Bool, _ appearance: XCUIDevice.Appearance) -> String {
        "\(on ? "on" : "off")-\(appearance == .dark ? "dark" : "light")"
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        attach(app.screenshot(), name)
    }

    @MainActor
    private func attach(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
