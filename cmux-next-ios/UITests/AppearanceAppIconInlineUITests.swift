import XCTest

/// Settings > Appearance holds the app icon picker itself (Aziz, 2026-12-19: "icon selection should be in
/// the appearance page no need for a new page, and rename home screen group title to App Icon"): an
/// "App Icon" section with the eight tiles and their footer, no "Home Screen" section and no row that
/// pushes a page. A tap picks the icon on the page. Light and dark, one frame of the page before and
/// after the pick (`cmux-next-ios-sim.sh test ui=AppearanceAppIconInlineUITests`).
final class AppearanceAppIconInlineUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor func testAppIconPickerIsOnAppearanceLight() { check("light") }
    @MainActor func testAppIconPickerIsOnAppearanceDark() { check("dark") }

    @MainActor private func check(_ appearance: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", appearance, "-cmux-mobile-settings-page", "appearance"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 60), "\(appearance): Appearance page")
        pause(1)
        shot(app, "\(appearance)-page")

        // The section is titled App Icon; the old Home Screen title and its push row are gone.
        let header = app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "App Icon")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 10), "\(appearance): no App Icon section header")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "Home Screen")).firstMatch.exists,
                       "\(appearance): a Home Screen section is still on the page")
        XCTAssertFalse(app.buttons["settings.appIcon"].exists, "\(appearance): the App Icon push row is still on the page")

        // Every tile is on Appearance itself, with the footer under them.
        for name in AppIconPickerUITests.choices {
            XCTAssertTrue(app.buttons["settings.appIcon.\(name)"].waitForExistence(timeout: 5), "\(appearance): no tile \(name) on Appearance")
        }
        let footer = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Automatic follows your Home Screen")).firstMatch
        if !footer.exists { app.swipeUp() }
        XCTAssertTrue(footer.waitForExistence(timeout: 5), "\(appearance): no footer under the icons")
        shot(app, "\(appearance)-footer")

        // A tap picks the icon here, without leaving Appearance.
        pick(app, "AppIcon-Mono")
        XCTAssertTrue(app.navigationBars["Appearance"].exists, "\(appearance): the tap left Appearance")
        XCTAssertTrue(app.buttons["settings.appIcon.AppIcon-Mono"].isSelected, "\(appearance): Mono is not chosen")
        XCTAssertFalse(app.buttons["settings.appIcon.AppIcon"].isSelected, "\(appearance): Automatic is still chosen")
        shot(app, "\(appearance)-picked-mono")

        // Back to Automatic, for the next test.
        pick(app, "AppIcon")
        XCTAssertTrue(app.buttons["settings.appIcon.AppIcon"].isSelected, "\(appearance): Automatic is not chosen again")
        app.terminate()
    }

    /// Tap a tile and accept iOS's "You have changed the icon" alert.
    @MainActor private func pick(_ app: XCUIApplication, _ name: String) {
        let tile = app.buttons["settings.appIcon.\(name)"]
        XCTAssertTrue(tile.waitForExistence(timeout: 10), "no tile \(name)")
        tile.tap()
        let ok = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["OK"]
        if ok.waitForExistence(timeout: 5) { ok.tap() }
        pause(1)
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "appearance-appicon-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
