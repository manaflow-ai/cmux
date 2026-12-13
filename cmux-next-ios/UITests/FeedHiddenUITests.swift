import XCTest

/// The Feed is hidden (`FeedGate`) unless a DEV build's `features.feed` switch is on; Release builds
/// ignore the switch and always hide it. With it hidden the tab bar is Chief, Workspaces, Settings,
/// with no gap; a launch or a saved tab on the Feed opens Chief. With the switch on everything is as
/// before. Each case is captured in light and in dark (attachments `<case>-<off|on>-<light|dark>`).
/// A tapped notification's route is covered by `FeedDevOnlyTests` (every target and route kind): a
/// mock sign-in publishes no push account, so a routable push in this rig is withheld as another
/// account's (`ServicePush.withheld`, as `OnboardingPushShotUITests` notes) and can't be tapped here.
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
        let app = launch(switchOn: on, appearance: appearance, arguments: ["-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore"])
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 30), "the shell's tab bar shows")
        sleep(2)
        attach(app, "tabbar-\(Self.name(on, appearance))")
        let titles = on ? ["Chief", "Workspaces", "Feed", "Settings"] : ["Chief", "Workspaces", "Settings"]
        XCTAssertEqual(bar.buttons["Feed"].exists, on, "the Feed tab shows only with the switch on")
        // The intended order, left to right, and nothing else in the bar.
        let xs = titles.map { bar.buttons[$0].frame.midX }
        XCTAssertEqual(xs, xs.sorted(), "tabs in order \(titles)")
        // The Search tab sits apart at the trailing end (SearchTabUITests); the rest are these.
        XCTAssertEqual(bar.buttons.matching(NSPredicate(format: "label != 'Search'")).count, titles.count, "only \(titles) in the bar")
        // No gap: the tabs spread across the bar evenly. Between their edges, not their centers:
        // beside the Search tab the bar sizes each tab to its title ("Workspaces" is the widest).
        let frames = titles.map { bar.buttons[$0].frame }
        let gaps = zip(frames.dropFirst(), frames).map { $0.minX - $1.maxX }
        if let lo = gaps.min(), let hi = gaps.max() { XCTAssertLessThan(hi - lo, 4, "even spacing, no hole where the Feed was: \(gaps)") }
    }

    // MARK: A launch or a saved tab on the Feed

    @MainActor func testLaunchTabFeedOpensChiefLight() throws { try launchOnFeed(.light) }
    @MainActor func testLaunchTabFeedOpensChiefDark() throws { try launchOnFeed(.dark) }

    /// `-cmux-mobile-tab feed` (a requested Feed) with the Feed hidden: Chief.
    @MainActor
    private func launchOnFeed(_ appearance: XCUIDevice.Appearance) throws {
        let app = launch(switchOn: false, appearance: appearance, arguments: ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"])
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        sleep(2)
        attach(app, "launch-tab-feed-\(Self.name(false, appearance))")
        XCTAssertTrue(app.tabBars.buttons["Chief"].isSelected, "Chief, the first tab")
        XCTAssertFalse(app.navigationBars["Feed"].exists)
    }

    @MainActor func testSavedFeedTabOpensChiefLight() throws { try savedFeedTab(.light) }
    @MainActor func testSavedFeedTabOpensChiefDark() throws { try savedFeedTab(.dark) }

    /// Left on the Feed with the switch on (as a TestFlight build that had the Feed left it), then
    /// relaunched with it hidden and the launch restore on: Chief, never a blank screen.
    @MainActor
    private func savedFeedTab(_ appearance: XCUIDevice.Appearance) throws {
        let first = launch(switchOn: true, appearance: appearance, arguments: ["-cmux-mobile-tab", "feed"])
        XCTAssertTrue(first.tabBars.firstMatch.waitForExistence(timeout: 30))
        // A launch tab is not saved (only a move is): go to the Feed as a person does, so the saved
        // place is the Feed and not what an earlier test on this simulator left (a workspace).
        first.tabBars.buttons["Workspaces"].tap()
        first.tabBars.buttons["Feed"].tap()
        XCTAssertTrue(first.tabBars.buttons["Feed"].isSelected, "on the Feed before the relaunch")
        sleep(2)
        attach(first, "saved-feed-before-\(Self.name(true, appearance))")
        first.terminate()
        let app = launch(switchOn: false, appearance: appearance, arguments: [])
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        sleep(3)
        attach(app, "saved-feed-after-\(Self.name(false, appearance))")
        XCTAssertTrue(app.tabBars.buttons["Chief"].isSelected, "the saved Feed tab opens Chief")
        XCTAssertFalse(app.tabBars.buttons["Feed"].exists)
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
        // The app's own appearance setting wins over the simulator's: name it too.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.settings.appearance", appearance == .dark ? "dark" : "light",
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
