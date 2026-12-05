import XCTest

/// Gallery of every Settings page (mock data), dark and light: each page from its top to its end,
/// one frame per screen, plus the paths a page opens (team editor sheet, one Mac's terminal size,
/// the Browser choices, Developer > Switches). Screens only: it asserts each page opened, no taste
/// (`cmux-next-ios-sim.sh test ui=SettingsPagesGalleryUITests`).
final class SettingsPagesGalleryUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// `SettingsRoute` names (`-cmux-mobile-settings-page`), with the title each page shows.
    static let pages: [(route: String, title: String)] = [
        ("account", "Account"), ("team", "Manaflow"), ("devices", "Devices"), ("terminal", "Terminal"),
        ("terminalSizing", "Terminal Size When Shared"), ("composer", "Composer"), ("browser", "Browser"),
        ("accentColor", "Accent color"), ("notifications", "Notifications"), ("transport", "Connection"),
        ("acknowledgements", "Acknowledgements"), ("devSwitches", "Switches"),
    ]

    @MainActor func testRootDark() { root("dark") }
    @MainActor func testRootLight() { root("light") }
    @MainActor func testPagesDark() { pages("dark") }
    @MainActor func testPagesLight() { pages("light") }
    @MainActor func testPathsDark() { paths("dark") }
    @MainActor func testPathsLight() { paths("light") }
    /// The restyled pages at the largest accessibility text size (AX5), dark.
    @MainActor func testRestyledPagesAX5() {
        for page in ["root", "transport", "browser", "terminal", "terminalSizing"] {
            let app = launch("dark", page: page == "root" ? nil : page, extra: Self.ax5)
            pause(3)
            scrollThrough(app, "\(page)AX5-dark")
            app.terminate()
        }
        let app = launch("dark", page: "team", extra: Self.ax5)
        let edit = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Color and icon'")).firstMatch
        if edit.waitForExistence(timeout: 30) {
            edit.tap()
            pause(1.5)
            shot(app, "teamEditorAX5-dark-0")
        }
        app.terminate()
    }

    static let ax5 = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    @MainActor private func root(_ appearance: String) {
        let app = launch(appearance, page: nil)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30), "\(appearance): Settings root")
        scrollThrough(app, "root-\(appearance)")
        app.terminate()
    }

    @MainActor private func pages(_ appearance: String) {
        for page in Self.pages {
            let app = launch(appearance, page: page.route)
            XCTAssertTrue(app.navigationBars[page.title].waitForExistence(timeout: 30), "\(appearance): \(page.route)")
            pause(1)
            scrollThrough(app, "\(page.route)-\(appearance)")
            app.terminate()
        }
    }

    /// The pages and sheets reached from a page rather than launched straight into.
    @MainActor private func paths(_ appearance: String) {
        // Team > Color and icon: the appearance editor sheet.
        var app = launch(appearance, page: "team")
        let edit = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Color and icon'")).firstMatch
        if edit.waitForExistence(timeout: 30) {
            edit.tap()
            pause(1.5)
            shot(app, "teamEditor-\(appearance)-0")
            // Custom: the character field, in the taller sheet.
            let custom = app.buttons["Custom"].firstMatch
            if custom.waitForExistence(timeout: 5) {
                custom.tap()
                pause(1.5)
                shot(app, "teamEditorCustom-\(appearance)-0")
            }
        } else { XCTFail("\(appearance): Color and icon") }
        app.terminate()
        // Terminal Size When Shared > the first Mac.
        app = launch(appearance, page: "terminalSizing")
        let mac = app.cells.firstMatch
        if mac.waitForExistence(timeout: 30) {
            mac.tap()
            pause(2)
            shot(app, "terminalSizingMac-\(appearance)-0")
        } else { XCTFail("\(appearance): a Mac row") }
        app.terminate()
        // Browser: each choice, with the section it adds.
        app = launch(appearance, page: "browser")
        for choice in ["phone", "stream", "automatic"] {
            let row = app.buttons["settings.browser.openDefault.\(choice)"]
            if row.waitForExistence(timeout: 30) {
                row.tap()
                pause(0.8)
                shot(app, "browser\(choice.prefix(1).uppercased() + choice.dropFirst())-\(appearance)-0")
            } else { XCTFail("\(appearance): browser \(choice)") }
        }
        app.terminate()
        // Transport with Connection details open (the Developer section, DEBUG).
        app = launch(appearance, page: "transport", extra: ["-cmux-mobile-transport-details", "YES"])
        if app.navigationBars["Connection"].waitForExistence(timeout: 30) {
            pause(1)
            scrollThrough(app, "transportDetails-\(appearance)")
        } else { XCTFail("\(appearance): transport details") }
        app.terminate()
        // Notifications with permission off would need the system prompt: not here.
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

    /// One frame per screen, swiping up until the page stops moving (at most 8 screens).
    @MainActor private func scrollThrough(_ app: XCUIApplication, _ name: String) {
        var last = app.screenshot().pngRepresentation
        shot(app, "\(name)-0")
        for index in 1...8 {
            app.swipeUp(velocity: 900)
            pause(1)
            let now = app.screenshot().pngRepresentation
            if now == last { break }
            last = now
            shot(app, "\(name)-\(index)")
        }
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "settings-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
