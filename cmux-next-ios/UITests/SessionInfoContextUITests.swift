import XCTest

/// The context window's reading lives in Session Info (Aziz, 2026-12-17: "move this information to
/// session info"; it was the composer's pie). On the demo chat (a mock agent whose window is
/// `CMUX_MOBILE_MOCK_CONTEXT_USED` tokens of 200K), the chat's title menu opens Session Info, and its
/// Context row reads the share used and the tokens, in light and dark and at AX5, where the row
/// stacks and must still show. Each step attaches a screenshot.
///
///     scripts/ios-live/ios-live test test ui=SessionInfoContextUITests
final class SessionInfoContextUITests: XCTestCase {
    static let ax5 = "UICTContentSizeCategoryAccessibilityXXXL"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testContextUsageShowsInSessionInfoLight() { check(look: "light", used: 48_000, percent: 24, tokens: "48K of 200K tokens") }
    @MainActor func testContextUsageShowsInSessionInfoDark() { check(look: "dark", used: 48_000, percent: 24, tokens: "48K of 200K tokens") }
    @MainActor func testNearlyFullContextShowsInSessionInfo() {
        check(look: "light", used: 176_000, percent: 88, tokens: "176K of 200K tokens", nearlyFull: true)
    }
    @MainActor func testContextUsageShowsInSessionInfoAX5() {
        check(look: "dark", used: 176_000, percent: 88, tokens: "176K of 200K tokens", nearlyFull: true, category: Self.ax5)
    }

    @MainActor
    private func check(look: String, used: Int, percent: Int, tokens: String, nearlyFull: Bool = false, category: String? = nil) {
        let name = "session-info__\(look)__\(used)\(category == nil ? "" : "__ax5")"
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_CONTEXT_USED"] = "\(used)"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-demo", "disclosure-chat"]
        if let category { app.launchArguments += ["-UIPreferredContentSizeCategoryName", category] }
        app.launch()
        defer { app.terminate() }

        // The chat's title (the topmost button named for the demo chat) opens its menu.
        let named = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Refactor transport'"))
        XCTAssertTrue(named.firstMatch.waitForExistence(timeout: 30), "no chat title\n\(app.debugDescription)")
        let title = named.allElementsBoundByIndex.filter { $0.isHittable }.min { $0.frame.minY < $1.frame.minY }
        guard let title else { return XCTFail("the chat title is not on screen\n\(app.debugDescription)") }
        title.tap()
        // A chat in a workspace tab opens the tab's drawer, whose row is `tabs.tabMenu.chat.sessionInfo`;
        // a chat pushed on its own opens its title menu, whose row is named Session Info.
        let item = app.buttons.matching(NSPredicate(format: "label == 'Session Info' OR identifier ENDSWITH 'chat.sessionInfo'")).firstMatch
        // At AX5 the menu's rows are tall and Session Info is under the fold: the menu scrolls.
        _ = item.waitForExistence(timeout: 5)
        for _ in 0..<5 where !item.isHittable {
            app.collectionViews.allElementsBoundByIndex.last?.swipeUp()
        }
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the title menu has Session Info\n\(app.debugDescription)")
        item.tap()
        XCTAssertTrue(app.navigationBars["Session Info"].waitForExistence(timeout: 15), "Session Info opens\n\(app.debugDescription)")

        let row = app.descendants(matching: .any)["chat.info.context"].firstMatch
        for _ in 0..<8 where !(row.exists && row.isHittable) { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(name): Session Info has the Context row\n\(app.debugDescription)")
        // Short drags until the whole row is on screen (at AX5 it is taller than half the screen).
        let window = app.windows.firstMatch.frame
        for _ in 0..<8 where row.frame.maxY > window.maxY - 8 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        }
        attach(app, name)
        let value = row.value as? String ?? ""
        XCTAssertEqual(row.label, "Context used", "\(name): the row's label")
        XCTAssertTrue(value.contains("\(percent) percent"), "\(name): the row reads \(percent) percent, got '\(value)'")
        XCTAssertTrue(value.contains(tokens), "\(name): the row reads '\(tokens)', got '\(value)'")
        XCTAssertEqual(value.contains("nearly full"), nearlyFull, "\(name): nearly full is said only at 80 % and up, got '\(value)'")
        XCTAssertTrue(row.frame.width > 0 && app.windows.firstMatch.frame.contains(row.frame),
                      "\(name): the row fits the screen (\(row.frame))")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
