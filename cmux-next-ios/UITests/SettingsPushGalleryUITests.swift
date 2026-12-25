import XCTest

/// Settings as a short root of tile rows, each pushing its page, with Settings search (Aziz, 2026-12-15).
/// Proves search finds a setting, says when nothing matches, and that a result pushes its page with its parent
/// under it; and frames every page light and dark and the root and search at small and accessibility text sizes
/// (`cmux-next-ios-sim.sh test ui=SettingsPushGalleryUITests`, with `device=` for other phones).
final class SettingsPushGalleryUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// Route names (`-cmux-mobile-settings-page`) and the title each page shows.
    static let pages: [(route: String, title: String)] = [
        ("general", "General"), ("appearance", "Appearance"), ("terminal", "Terminal"), ("browser", "Browser"),
        ("composer", "Composer"), ("notifications", "Notifications"), ("privacy", "Privacy & Security"),
        ("developer", "Developer"), ("help", "Help"), ("about", "About"), ("devices", "Devices"), ("transport", "Connection"),
    ]

    @MainActor func testSearchFindsAndOpensASetting() {
        let app = launch("dark")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        search(app, "accent")
        let result = app.buttons["settings.search.result.appearance.accent"]
        XCTAssertTrue(result.waitForExistence(timeout: 10), "Accent color is a result\n\(app.debugDescription)")
        result.tap()
        XCTAssertTrue(app.navigationBars["Accent color"].waitForExistence(timeout: 10), "the result pushes Accent color")
        app.navigationBars["Accent color"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 10), "Back goes to Appearance, its parent")
    }

    @MainActor func testSearchWithNoMatchSaysSo() {
        let app = launch("light")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        search(app, "zzqx")
        XCTAssertTrue(app.descendants(matching: .any)["settings.search.empty"].firstMatch.waitForExistence(timeout: 10),
                      "the empty state\n\(app.debugDescription)")
    }

    @MainActor func testRootAndPagesLight() { gallery("light") }
    @MainActor func testRootAndPagesDark() { gallery("dark") }

    /// The root, one page and search at the smallest text size and at two accessibility sizes.
    @MainActor func testDynamicType() {
        for (name, size) in [("xs", "UICTContentSizeCategoryXS"), ("ax3", "UICTContentSizeCategoryAccessibilityL"),
                             ("ax5", "UICTContentSizeCategoryAccessibilityXXXL")] {
            let extra = ["-UIPreferredContentSizeCategoryName", size]
            var app = launch("dark", extra: extra)
            if app.navigationBars["Settings"].waitForExistence(timeout: 30) {
                scrollThrough(app, "root-\(name)-dark")
                app.swipeDown(velocity: 2000)
                app.swipeDown(velocity: 2000)
                search(app, "terminal")
                pause(1)
                shot(app, "search-\(name)-dark-0")
            } else { XCTFail("\(name): root") }
            app.terminate()
            app = launch("dark", page: "general", extra: extra)
            if app.navigationBars["General"].waitForExistence(timeout: 30) {
                shot(app, "general-\(name)-dark-0")
            } else { XCTFail("\(name): General") }
            app.terminate()
        }
    }

    /// The root and search on whichever phone the step boots (`device=`), for the sizes matrix.
    @MainActor func testRootOnThisDevice() {
        let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.replacingOccurrences(of: " ", with: "-") ?? "device"
        for look in ["light", "dark"] {
            let app = launch(look)
            guard app.navigationBars["Settings"].waitForExistence(timeout: 30) else { XCTFail("\(device) \(look): root"); continue }
            shot(app, "device-\(device)-root-\(look)-0")
            search(app, "pri")
            pause(1)
            shot(app, "device-\(device)-search-\(look)-0")
            app.terminate()
        }
    }

    @MainActor private func gallery(_ look: String) {
        var app = launch(look)
        if app.navigationBars["Settings"].waitForExistence(timeout: 30) {
            scrollThrough(app, "root-\(look)")
            app.swipeDown(velocity: 2000)
            app.swipeDown(velocity: 2000)
            search(app, "pri")
            pause(1)
            shot(app, "searchResults-\(look)-0")
            app.searchFields.firstMatch.buttons["Clear text"].firstMatch.tap()
            app.searchFields.firstMatch.typeText("zzqx")
            pause(1)
            shot(app, "searchEmpty-\(look)-0")
        } else { XCTFail("\(look): root") }
        app.terminate()
        for page in Self.pages {
            app = launch(look, page: page.route)
            XCTAssertTrue(app.navigationBars[page.title].waitForExistence(timeout: 30), "\(look): \(page.route)")
            pause(1)
            scrollThrough(app, "page-\(page.route)-\(look)", max: 3)
            app.terminate()
        }
    }

    @MainActor private func search(_ app: XCUIApplication, _ text: String) {
        let field = app.searchFields.firstMatch
        if !field.waitForExistence(timeout: 5) { app.swipeDown(velocity: 1500) }
        guard field.waitForExistence(timeout: 10) else { return XCTFail("no search field\n\(app.debugDescription)") }
        field.tap()
        field.typeText(text)
    }

    @MainActor private func launch(_ look: String, page: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", look]
        if let page { app.launchArguments += ["-cmux-mobile-settings-page", page] }
        app.launchArguments += extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// One frame per screen, swiping up until the page stops moving.
    @MainActor private func scrollThrough(_ app: XCUIApplication, _ name: String, max: Int = 6) {
        var last = app.screenshot().pngRepresentation
        shot(app, "\(name)-0")
        for index in 1...max {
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
        attachment.name = "settingspush-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
