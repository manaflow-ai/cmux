import XCTest

/// Settings > Appearance > App Icon: each icon can be picked and reaches the Home Screen, Automatic
/// goes back to the primary icon, and the choice survives a relaunch. One frame per state, light and
/// dark, plus the Home Screen after each pick (`cmux-next-ios-sim.sh test ui=AppIconPickerUITests`).
final class AppIconPickerUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// The picker's tiles, by their accessibility ids (`settings.appIcon.<alternate name>`), in page order.
    static let choices = ["AppIcon-Light", "AppIcon-Dark", "AppIcon-Mono", "AppIcon-Tinted", "AppIcon-TintedDark", "AppIcon-Clear", "AppIcon-ClearDark", "AppIcon"]

    @MainActor func testPickEveryIconLight() { pickEvery("light") }
    @MainActor func testPickEveryIconDark() { pickEvery("dark") }

    /// The choice is iOS's own (`alternateIconName`): a relaunch shows it chosen, on the page, on
    /// Appearance's row and in About's header.
    @MainActor func testChoiceSurvivesRelaunch() {
        var app = launch("light", page: "appIcon")
        XCTAssertTrue(app.navigationBars["App Icon"].waitForExistence(timeout: 30))
        pick(app, "AppIcon-Mono")
        app.terminate()

        // One cold launch onto Appearance: its row names Mono, and the page it opens shows Mono chosen.
        app = launch("light", page: "appearance")
        let row = app.buttons["settings.appIcon"]
        XCTAssertTrue(row.waitForExistence(timeout: 60))
        XCTAssertTrue(row.label.contains("Mono"), "Appearance's row says \(row.label)")
        shot(app, "relaunch-mono-appearance")
        row.tap()
        XCTAssertTrue(app.navigationBars["App Icon"].waitForExistence(timeout: 10))
        XCTAssertTrue(tile(app, "AppIcon-Mono").isSelected, "Mono is not chosen after a relaunch")
        XCTAssertFalse(tile(app, "AppIcon").isSelected)
        pause(1)
        shot(app, "relaunch-mono-picker")

        // Back to Automatic: the primary icon again.
        pick(app, "AppIcon")
        XCTAssertTrue(tile(app, "AppIcon").isSelected)
        app.terminate()
    }

    /// The page at the largest accessibility text size: one icon per row beside its name.
    @MainActor func testPickerAX5() {
        let app = launch("dark", page: "appIcon", extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertTrue(app.navigationBars["App Icon"].waitForExistence(timeout: 30))
        pause(1)
        shot(app, "ax5-dark-top")
        app.swipeUp()
        pause(1)
        shot(app, "ax5-dark-bottom")
        app.terminate()
    }

    /// Every icon on a tinted and a clear Home Screen (SpringBoard's Edit > Customize). Proof only: when
    /// this iOS names the controls differently the test records what it saw and skips.
    @MainActor func testEveryIconOnTintedAndClearHomeScreens() throws {
        let app = launch("light", page: "appIcon")
        XCTAssertTrue(app.navigationBars["App Icon"].waitForExistence(timeout: 60))
        for look in ["Tinted", "Clear"] {
            guard setHomeScreenLook(look) else {
                setHomeScreenLook("Default")
                throw XCTSkip("SpringBoard's Customize has no \(look) control on this iOS")
            }
            for name in Self.choices {
                app.activate()
                pause(1)
                pick(app, name)
                homeShot("\(look.lowercased())-home-\(name)")
            }
        }
        setHomeScreenLook("Default")
        app.activate()
        pick(app, "AppIcon")
        app.terminate()
    }

    /// Home Screen > long press > Edit > Customize > `look` (Default, Dark, Clear, Tinted).
    @discardableResult @MainActor private func setHomeScreenLook(_ look: String) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        pause(1.5)
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).press(forDuration: 1.6)
        pause(1.5)
        shot(nil, "customize-\(look)-1-editing")
        let edit = springboard.buttons["Edit"]
        if edit.waitForExistence(timeout: 3) { edit.tap(); pause(1) }
        let customize = [springboard.buttons["Customize"], springboard.menuItems["Customize"],
                         springboard.staticTexts["Customize"]].first { $0.waitForExistence(timeout: 2) }
        guard let customize else {
            shot(nil, "customize-\(look)-2-no-customize")
            XCUIDevice.shared.press(.home)
            return false
        }
        customize.tap()
        pause(2)
        shot(nil, "customize-\(look)-2-sheet")
        let control = [springboard.buttons[look], springboard.staticTexts[look], springboard.otherElements[look]]
            .first { $0.waitForExistence(timeout: 2) }
        guard let control else {
            XCUIDevice.shared.press(.home)
            pause(1)
            XCUIDevice.shared.press(.home)
            return false
        }
        control.tap()
        pause(2)
        shot(nil, "customize-\(look)-3-picked")
        // Close the sheet and leave editing.
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        pause(1)
        XCUIDevice.shared.press(.home)
        pause(1.5)
        return true
    }

    @MainActor private func pickEvery(_ appearance: String) {
        let app = launch(appearance, page: "appIcon")
        XCTAssertTrue(app.navigationBars["App Icon"].waitForExistence(timeout: 30), "\(appearance): App Icon page")
        pause(1)
        shot(app, "\(appearance)-initial")
        for name in Self.choices {
            pick(app, name)
            XCTAssertTrue(tile(app, name).isSelected, "\(appearance): \(name) is not chosen")
            shot(app, "\(appearance)-picked-\(name)")
            // The Home Screen with the icon iOS now shows.
            homeShot("\(appearance)-home-\(name)")
            app.activate()
            pause(1)
        }
        app.terminate()
    }

    /// Tap a tile and accept iOS's "You have changed the icon" alert.
    @MainActor private func pick(_ app: XCUIApplication, _ name: String) {
        let button = tile(app, name)
        XCTAssertTrue(button.waitForExistence(timeout: 10), "no tile \(name)")
        button.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let ok = springboard.alerts.buttons["OK"]
        if ok.waitForExistence(timeout: 5) {
            pause(0.5)
            shot(nil, "alert-\(name)")
            ok.tap()
        }
        pause(1)
    }

    private func tile(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons["settings.appIcon.\(name)"]
    }

    @MainActor private func launch(_ appearance: String, page: String?, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", appearance]
        if let page { app.launchArguments += ["-cmux-mobile-settings-page", page] }
        app.launchArguments += extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// The Home Screen page that holds cmux, whole and the icon alone (`<name>-icon`). SpringBoard
    /// redraws a changed icon late, so the shot waits for it.
    @MainActor private func homeShot(_ name: String) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        pause(1)
        let icon = springboard.icons["cmux"]
        for _ in 0..<4 where !(icon.exists && icon.isHittable) {
            springboard.swipeLeft()
            pause(1)
        }
        pause(3)
        shot(nil, name)
        if icon.exists && icon.isHittable {
            let attachment = XCTAttachment(screenshot: icon.screenshot())
            attachment.name = "appicon-\(name)-icon"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// The app's screen, or the whole screen (Home Screen, alerts) when `app` is nil.
    @MainActor private func shot(_ app: XCUIApplication?, _ name: String) {
        let screenshot = app?.screenshot() ?? XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "appicon-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
