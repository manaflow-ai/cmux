import XCTest

/// Three agent chat details Aziz flagged on 2026-12-04, read off the DEBUG agent chat gallery (the
/// shipping transcript, a mock agent):
/// - a Chief named "Chief" read "Chief [Chief]" over its bubble ("keep it only once");
/// - a code block's copy glyph was larger than its header and should morph like the answer's copy;
/// - a disclosure row washed a gray box while held ("the effect is redundant").
/// The press and the morph are motion: the run's recording (`video`) shows them, and each press's
/// time is printed (`CMUX_POLISH_PRESS`, Unix seconds: the simulator shares the host's clock).
final class AgentChatPolishUITests: XCTestCase {
    static let ax5 = "UICTContentSizeCategoryAccessibilityXXXL"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testChiefIsNamedOnce() {
        for look in ["light", "dark"] {
            let app = launch("incoming-agent", look: look)
            let bubble = app.descendants(matching: .any)["agent-chat.chief-bubble"]
            XCTAssertTrue(bubble.waitForExistence(timeout: 10), "no Chief bubble")
            shot(app, "polish__incoming-agent__\(look)")
            XCTAssertFalse(bubble.label.contains("Chief Chief"), "the Chief is named twice: \(bubble.label)")
            XCTAssertTrue(bubble.label.hasPrefix("From Chief: "), "the bubble's label is \(bubble.label)")
            app.terminate()
        }
    }

    /// The code card's copy at the standard size (the drawn card) and at AX5 (SwiftUI's `CodeCard`):
    /// it says Copied, then comes back. The glyph crops go side by side with the base's.
    @MainActor
    func testCodeCopyMorphsToACheckmarkAndBack() {
        for (size, category) in [("default", nil), ("ax5", Self.ax5)] as [(String, String?)] {
            for look in ["light", "dark"] {
                let app = launch("answer-code", look: look, category: category)
                XCTAssertTrue(copyButtons(app).firstMatch.waitForExistence(timeout: 10), "\(size) \(look): no code card copy button")
                Thread.sleep(forTimeInterval: 0.6)
                // The fixture has several code cards, the first scrolled under the header: tap one on screen.
                guard let copy = visibleCopy(app) else {
                    XCTFail("\(size) \(look): no code card copy button on screen")
                    return
                }
                // The tapped one is back when no button says Copied and the count of Copy code buttons is
                // what it was.
                let cards = copyButtons(app).count
                shot(app, "polish__code-copy__\(size)__\(look)__rest")
                attach(copy.screenshot(), "polish__code-copy__\(size)__\(look)__glyph-rest")
                print("CMUX_POLISH_PRESS copy \(size) \(look) \(String(format: "%.3f", Date().timeIntervalSince1970))")
                copy.tap()
                let copied = app.buttons["Copied"].firstMatch
                XCTAssertTrue(copied.waitForExistence(timeout: 2), "\(size) \(look): the copy button never says Copied")
                // At once, and of the whole app: the checkmark holds 1.5 s, and on a loaded simulator it can go
                // between an `exists` check and the element's screenshot, which then fails the test.
                attach(app.screenshot(), "polish__code-copy__\(size)__\(look)__glyph-copied")
                let back = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: copied)
                wait(for: [back], timeout: 4)
                XCTAssertEqual(copyButtons(app).count, cards, "\(size) \(look): the copy glyph never came back")
                app.terminate()
            }
        }
    }

    /// Holds three disclosure rows for a moment each (shorter than a long press) and lets them open, at
    /// AX5 where every row is SwiftUI; then at the standard size opens a thought and holds it to close
    /// it (an open row is SwiftUI there too). The recording shows whether a gray box washes behind the
    /// line while it is held (XCUITest cannot capture mid-press); `check-pressed-state.py` is the guard
    /// that fails a chat disclosure row given a press wash.
    @MainActor
    func testDisclosureRowsPressWithoutAWash() {
        let pattern = NSPredicate(format: "label MATCHES %@", "^(Thought|Read|Ran|Searched|Explored).*")
        for id in ["thought-collapsed", "tool-group", "command-succeeded"] {
            let app = launch(id, look: "light", category: Self.ax5)
            let row = app.buttons.matching(pattern).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(id): no disclosure row")
            shot(app, "polish__press__\(id)__ax5__rest")
            hold(row, "\(id) ax5")
            shot(app, "polish__press__\(id)__ax5__open")
            app.terminate()
        }
        let app = launch("thought-collapsed", look: "light")
        let thought = app.buttons.matching(pattern).firstMatch
        XCTAssertTrue(thought.waitForExistence(timeout: 10), "no thought row")
        thought.tap()
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, "polish__press__thought-open__default__open")
        let open = app.buttons.matching(pattern).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5), "the open thought has no header")
        hold(open, "thought-open default")
        shot(app, "polish__press__thought-open__default__closed")
        app.terminate()
    }

    @MainActor
    private func copyButtons(_ app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "label == %@", "Copy code"))
    }

    /// The lowest code card copy button a tap reaches (the newest card, above the composer), scrolling
    /// the transcript back a little when none is on screen.
    @MainActor
    private func visibleCopy(_ app: XCUIApplication) -> XCUIElement? {
        for _ in 0..<3 {
            if let copy = copyButtons(app).allElementsBoundByIndex.last(where: \.isHittable) { return copy }
            app.swipeDown()
            Thread.sleep(forTimeInterval: 0.6)
        }
        return nil
    }

    @MainActor
    private func hold(_ row: XCUIElement, _ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        print("CMUX_POLISH_PRESS \(name) \(String(format: "%.3f", Date().timeIntervalSince1970))")
        row.press(forDuration: 0.6)
        Thread.sleep(forTimeInterval: 1.4)
    }

    @MainActor
    private func launch(_ id: String, look: String, category: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery", id, "-cmux-mobile-gallery-appearance", look]
        if let category { app.launchArguments += ["-UIPreferredContentSizeCategoryName", category] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.\(id)"].waitForExistence(timeout: 30),
                      "the gallery's \(id) state never became ready")
        Thread.sleep(forTimeInterval: 0.8)
        return app
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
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
