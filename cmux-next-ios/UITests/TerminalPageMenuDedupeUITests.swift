import XCTest

/// Redundant-UI surfaces-04: the terminal page menu offers each action once. Paste is the key
/// row's Paste key (and the composer's + menu), Select All is in a selection's edit menu, and
/// Scroll to Bottom is the Jump to bottom pill, which shows exactly when it applies; the menu no
/// longer repeats them. The pill reads "Jump to bottom" to VoiceOver and Voice Control too, the
/// name it shows. Light and dark: the menu follows the system appearance (the page is dark).
final class TerminalPageMenuDedupeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testPageMenuAndPillDark() throws { try walk(look: "dark", appearance: .dark) }

    @MainActor
    func testPageMenuAndPillLight() throws { try walk(look: "light", appearance: .light) }

    @MainActor
    private func walk(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }

        // The page menu, opened by the toolbar's own action (`-tabs-kit-demo-page-menu`).
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-tabs-kit-demo-page-menu"]
        app.launch()
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 20), "composer field\n\(app.debugDescription)")
        let files = app.buttons["Files and Links"]
        XCTAssertTrue(files.waitForExistence(timeout: 10), "\(look): the page menu opened\n\(app.debugDescription)")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the menu settles")], timeout: 1)
        // One snapshot of the tree: reading element by element raced the menu's own updates
        // ("No matches found for Element at index 51").
        let rows = try Self.buttonLabels(app.snapshot())
        let note = XCTAttachment(string: "\(look) page menu buttons: \(rows)")
        note.name = "\(look)-menu-rows"
        note.lifetime = .keepAlways
        add(note)
        attach(app, "\(look)-menu")
        for kept in ["Files and Links", "Find…", "Clear", "Select Text…", "Send Text…", "Scroll to Top"] {
            XCTAssertTrue(app.buttons[kept].exists, "\(look): the menu keeps \(kept): \(rows)")
        }
        for gone in ["Select All", "Scroll to Bottom"] {
            XCTAssertFalse(app.buttons[gone].exists, "\(look): the menu no longer repeats \(gone): \(rows)")
        }
        // Paste: the key row's Paste key is the only one on screen (the menu row is gone).
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Paste' AND identifier != 'terminal.key.paste'")).count, 0,
                       "\(look): no Paste row in the menu: \(rows)")
        app.terminate()

        // The pill: scrolled up it shows, and its accessibility name is the one it draws.
        let page = XCUIApplication()
        page.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        page.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        page.launch()
        XCTAssertTrue(page.textViews["terminal.composer.field"].waitForExistence(timeout: 20), "composer field\n\(page.debugDescription)")
        let jump = page.buttons["terminal.jumpToBottom"]
        XCTAssertTrue(scrollUp(page, until: jump), "\(look): scrolled up, Jump to bottom shows\n\(page.debugDescription)")
        XCTAssertEqual(jump.label, "Jump to bottom", "\(look): the pill's accessibility name is the name it shows")
        XCTAssertTrue(page.buttons["Jump to bottom"].exists, "\(look): Voice Control's \"Tap Jump to bottom\" finds it")
        attach(page, "\(look)-pill")
        jump.tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5), "\(look): a tap goes to the bottom and hides it")
        attach(page, "\(look)-after-jump")
        page.terminate()
    }

    /// Every button's label in `snapshot`, in tree order.
    private static func buttonLabels(_ snapshot: XCUIElementSnapshot) -> [String] {
        (snapshot.elementType == .button ? [snapshot.label] : []) + snapshot.children.flatMap { buttonLabels($0) }
    }

    /// Drags the rows down (content scrolls up) until `target` shows.
    @MainActor
    private func scrollUp(_ app: XCUIApplication, until target: XCUIElement) -> Bool {
        for _ in 0..<12 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)))
            if target.waitForExistence(timeout: 1) { return true }
        }
        return false
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
