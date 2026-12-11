import XCTest

/// I23 (Aziz, 2026-12-03: "let's hide screen sharing from the ios app, since it's not fully fleshed
/// out. same for launch claude teams and launch codex teams."). Mock data, light and dark.
///
/// - Hidden (the three DEV switches off, as Release always is): no Settings > Screen Sharing row, no
///   Screen Sharing, Launch Claude Teams or Launch Codex Teams in a workspace's +, and the
///   Screen Sharing page's launch route opens Settings, not a blank page.
/// - `features.screenSharing` on: the row, + › Screen Sharing, its sheet and Open as Tab work as
///   before; turned off by link while its tab shows, the tab goes and a Mac tab shows.
///
/// Every launch names each unfinished feature's switch: a launch argument is stored in the app's defaults
/// (`DevSwitches.prepareAtLaunch`), so an earlier test's value would carry over.
final class UnfinishedFeaturesUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let hiddenEntries = ["Screen Sharing", "Launch Claude Teams", "Launch Codex Teams"]

    @MainActor func testHiddenByDefaultLightAndDark() {
        for appearance in ["light", "dark"] {
            let app = launch(appearance, screenSharing: "off", tab: "settings")
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(appearance): shell\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "hidden-\(appearance)-1-settings-top")
            var sawRow = app.buttons["settings.screenSharing"].exists
            for step in 0..<6 {
                app.swipeUp()
                pause(0.4)
                if step == 1 { attach(app, "hidden-\(appearance)-2-settings-middle") }
                sawRow = sawRow || app.buttons["settings.screenSharing"].exists
            }
            XCTAssertFalse(sawRow, "\(appearance): Settings lists no Screen Sharing row")

            openWorkspaceGrid(app)
            let plus = app.buttons["New"].firstMatch
            XCTAssertTrue(plus.waitForExistence(timeout: 15), "\(appearance): + menu\n\(app.debugDescription)")
            plus.tap()
            XCTAssertTrue(app.buttons["New Terminal"].firstMatch.waitForExistence(timeout: 10),
                          "\(appearance): the + menu opened\n\(app.debugDescription)")
            pause(0.8)
            attach(app, "hidden-\(appearance)-3-plus-menu")
            for title in Self.hiddenEntries {
                XCTAssertFalse(app.buttons[title].exists, "\(appearance): + lists no \(title)")
            }
            app.terminate()

            // The page's launch route (the old deep entry) opens Settings, never an empty page.
            let deep = launch(appearance, screenSharing: "off", tab: "settings", extra: ["-cmux-mobile-settings-page", "screenSharing"])
            XCTAssertTrue(deep.tabBars.firstMatch.waitForExistence(timeout: 30))
            pause(1.5)
            XCTAssertFalse(deep.navigationBars["Screen Sharing"].exists, "\(appearance): no Screen Sharing page")
            XCTAssertFalse(deep.descendants(matching: .any)["screenSharing.page"].exists)
            attach(deep, "hidden-\(appearance)-4-settings-page-route")
            deep.terminate()
        }
    }

    @MainActor func testScreenSharingSwitchShowsItAndHidesItLive() {
        for appearance in ["light", "dark"] {
            let app = launch(appearance, screenSharing: "on", tab: "settings")
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
            let row = app.buttons["settings.screenSharing"]
            for _ in 0..<6 where !row.exists { app.swipeUp(); pause(0.4) }
            XCTAssertTrue(row.waitForExistence(timeout: 5), "\(appearance): Screen Sharing row with its switch on\n\(app.debugDescription)")
            pause(0.6)
            attach(app, "shown-\(appearance)-1-settings-row")

            openWorkspaceGrid(app)
            app.buttons["New"].firstMatch.tap()
            let entry = app.buttons["Screen Sharing"].firstMatch
            XCTAssertTrue(entry.waitForExistence(timeout: 10), "\(appearance): + › Screen Sharing\n\(app.debugDescription)")
            pause(0.8)
            attach(app, "shown-\(appearance)-2-plus-menu")
            entry.tap()
            let open = app.buttons["screenSharing.openAsTab"].firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 15), "\(appearance): the sheet\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "shown-\(appearance)-3-sheet")
            open.tap()
            let pill = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "tabs.strip.chip.phone:screen-sharing", "Screen Sharing, Your Macs")).firstMatch
            XCTAssertTrue(pill.waitForExistence(timeout: 15), "\(appearance): the Screen Sharing tab\n\(app.debugDescription)")
            pause(1)
            attach(app, "shown-\(appearance)-4-tab")

            // Hidden while its tab shows: the tab goes and the workspace shows a Mac tab, not a blank page.
            // The system opens the link into the running app (`app.open` would relaunch it).
            openInPlace(URL(string: "cmux-dev://switch?name=features.screenSharing&value=off")!)
            XCTAssertTrue(pill.waitForNonExistence(timeout: 15), "\(appearance): the tab goes when hidden\n\(app.debugDescription)")
            // A Mac tab (chip id `tabs.strip.chip.<mac tab id>`, never `phone:`) is the current tab.
            let macTab = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND NOT (identifier BEGINSWITH %@) AND value CONTAINS %@",
                "tabs.strip.chip.", "tabs.strip.chip.phone:", "Current tab")).firstMatch
            XCTAssertTrue(macTab.waitForExistence(timeout: 10),
                          "\(appearance): a Mac tab shows instead\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "shown-\(appearance)-5-hidden-live-falls-back")
            app.terminate()
        }
    }

    /// Settings > Developer > Switches lists the three switches, each Hidden by default.
    @MainActor func testSwitchesPageListsTheThreeFeatures() {
        for appearance in ["light", "dark"] {
            let app = launch(appearance, screenSharing: "off", tab: "settings", extra: ["-cmux-mobile-settings-page", "devSwitches"])
            for name in ["features.screenSharing", "features.claudeTeams", "features.codexTeams"] {
                let row = app.buttons["settings.devswitch.\(name)"]
                for _ in 0..<4 where !row.exists { app.swipeUp(); pause(0.4) }
                XCTAssertTrue(row.waitForExistence(timeout: 20), "\(appearance): \(name) row\n\(app.debugDescription)")
                XCTAssertTrue(row.label.contains("Hidden") || ((row.value as? String) ?? "").contains("Hidden"),
                              "\(appearance): \(name) is Hidden by default (\(row.label))")
            }
            pause(1)
            attach(app, "switches-\(appearance)")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor private func launch(_ appearance: String, screenSharing: String, tab: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", tab,
                                "-cmuxMobile.settings.appearance", appearance,
                                "-devswitch.features.screenSharing", screenSharing]
        app.launchArguments += Self.otherSwitches.flatMap { ["-devswitch.features.\($0)", "off"] } + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// Every other unfinished feature's switch, named off on each launch.
    static let otherSwitches = ["claudeTeams", "codexTeams", "chiefCalls", "webrtcTransport", "matchMacTheme", "longPressMenus"]

    /// Opens `url` the way another app would, into the running app. `XCUIApplication.open` ends the
    /// running app and launches it again with the URL, so nothing on screen would be live any more.
    @MainActor private func openInPlace(_ url: URL) {
        XCUIDevice.shared.system.open(url)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"].firstMatch
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
    }

    @MainActor private func openWorkspaceGrid(_ app: XCUIApplication) {
        let workspaces = app.tabBars.buttons["Workspaces"].firstMatch
        if workspaces.waitForExistence(timeout: 10) { workspaces.tap() }
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs' OR label BEGINSWITH[c] 'Show All Tabs' OR label BEGINSWITH[c] 'Tab overview'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15), "tabs button\n\(app.debugDescription)")
        tabs.tap()
        pause(1)
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
