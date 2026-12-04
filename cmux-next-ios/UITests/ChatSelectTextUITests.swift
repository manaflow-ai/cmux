import XCTest

/// Aziz, 2026-12-03: transcript rows get no long-press menu. A hold on chat text selects it in
/// place, as text does everywhere on iOS: the held word with handles, the loupe while it is held,
/// then the edit menu's Copy and Look Up (the shared `InPlaceTextSelection`, whose stand-in text
/// view is `chat.inPlaceSelection`). The row's actions are the answer's copy, share, retry and
/// more buttons; a prompt's Edit and Resend is in its answer's More menu. Before (CMUX-33), a
/// hold lifted the row into a menu whose Select Text opened the text in a sheet.
///
/// Both transcript paths: the native rows (standard text size) select a range in place; the
/// SwiftUI rows (every row at accessibility sizes) take the hold with `.textSelection` and show
/// the system's Copy. Light and dark; each state is attached as a screenshot.
final class ChatSelectTextUITests: XCTestCase {
    /// Rows of the long-press menus transcript rows had: none may show on a hold.
    static let menuRows = ["Select Text", "Edit and Resend", "Copy as Markdown", "Copy as Sent", "Copy Table", "Open Diff", "Copy Path"]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testHoldSelectsTextInPlaceNativeRows() {
        for mode in ["light", "dark"] {
            run(name: "native-\(mode)", mode: mode, arguments: []) { app, paragraph in
                let selection = app.textViews["chat.inPlaceSelection"]
                paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3)).press(forDuration: 1.0)
                XCTAssertTrue(self.selected(selection, in: app), "a hold on the answer selects in place\n\(app.debugDescription)")
                XCTAssertFalse((selection.label).isEmpty, "a word is selected, as a range")
                self.assertNoMenu(app)
                self.attach(app, "native-\(mode)-hold-answer")
                self.dismiss(selection, in: app)

                // The person's prompt, in its bubble.
                let prompt = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label BEGINSWITH %@", "Audit the transport switch")).firstMatch
                if prompt.exists, prompt.frame.minY > app.navigationBars.firstMatch.frame.maxY + 8 {
                    prompt.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3)).press(forDuration: 1.0)
                    XCTAssertTrue(self.selected(selection, in: app), "a hold on the prompt selects in place\n\(app.debugDescription)")
                    self.assertNoMenu(app)
                    self.attach(app, "native-\(mode)-hold-prompt")
                    self.dismiss(selection, in: app)
                }
            }
        }
    }

    @MainActor
    func testHoldSelectsTextWithNoMenuSwiftUIRows() {
        run(name: "swiftui", mode: "light", arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]) { app, paragraph in
            paragraph.press(forDuration: 1.2)
            let copy = app.descendants(matching: .any).matching(NSPredicate(
                format: "label == 'Copy' AND (elementType == %d OR elementType == %d)",
                XCUIElement.ElementType.menuItem.rawValue, XCUIElement.ElementType.button.rawValue
            )).firstMatch
            XCTAssertTrue(copy.waitForExistence(timeout: 5) || app.textViews["chat.inPlaceSelection"].exists,
                          "a hold selects the text with the system's Copy\n\(app.debugDescription)")
            self.assertNoMenu(app)
            self.attach(app, "swiftui-hold-answer")
        }
    }

    @MainActor
    private func run(name: String, mode: String, arguments: [String], check: (XCUIApplication, XCUIElement) -> Void) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", mode,
                                "-cmux-mobile-demo", "disclosure-chat"] + arguments
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.navigationBars.buttons["More"].firstMatch.waitForExistence(timeout: 30),
                      "the pushed agent chat opens\n\(app.debugDescription)")
        // The newest answer's first paragraph, near the bottom where the chat opens. Small drags
        // only: scrolling up into the earlier turns' incoming agent-message cards crashes the
        // base app (a SwiftUI stack overflow in AgentSenderIcon while the list prefetches).
        let paragraph = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "The transport switch holds up")).firstMatch
        let window = app.windows.firstMatch
        // Fully below the navigation bar: `isHittable` holds for a paragraph half under the bar,
        // and a press at its center then lands on the bar.
        let barBottom = app.navigationBars.firstMatch.frame.maxY
        func clear() -> Bool { paragraph.exists && paragraph.frame.minY > barBottom + 8 && paragraph.frame.maxY < window.frame.maxY - 140 }
        for _ in 0..<6 where !clear() {
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: paragraph.exists ? 120 : 180)))
        }
        XCTAssertTrue(clear(), "the answer paragraph is fully on screen\n\(app.debugDescription)")
        attach(app, "\(name)-chat")
        check(app, paragraph)
    }

    /// None of the old long-press menus' rows shows.
    @MainActor
    private func assertNoMenu(_ app: XCUIApplication) {
        for row in Self.menuRows {
            XCTAssertFalse(app.buttons[row].exists, "no long-press menu: \(row) does not show\n\(app.debugDescription)")
        }
    }

    @MainActor
    private func selected(_ selection: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 5) -> Bool {
        let menu = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Look Up'")).firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if selection.exists && (menu.exists || !selection.label.isEmpty) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }

    @MainActor
    private func dismiss(_ selection: XCUIElement, in app: XCUIApplication) {
        // A tap elsewhere clears the selection (and opens nothing).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: selection)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed, "a tap outside clears the selection\n\(app.debugDescription)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
