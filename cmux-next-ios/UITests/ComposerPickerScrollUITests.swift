import XCTest

/// Issue 89369: in an active chat with the keyboard up, the composer's agent picker flashed, jumped back
/// to its first row and sometimes closed while its rows were scrolled. The picker's data changed while it
/// was open (`CMUX_MOBILE_MOCK_PICKER_CHURN`, `MockAgentSession+PickerChurn`) and SwiftUI replaced the open
/// menu's content. The menu is scrolled to its last agent, then left alone for four seconds of streaming:
/// that row must stay exactly where it is. The menu still closes when the person closes it.
final class ComposerPickerScrollUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Streamed tokens, turns ending and starting, and the same picker values sent again.
    @MainActor func testScrolledPickerHoldsStillWhileTheChatStreams() { holdsStill("turns,same") }
    /// The Mac's agents again with a value no row shows changed.
    @MainActor func testScrolledPickerHoldsStillWhenAnUnshownValueChanges() { holdsStill("hidden") }
    /// The Mac's agents with a model more or less in one agent's list.
    @MainActor func testScrolledPickerHoldsStillWhenTheMacsListChanges() { holdsStill("turns,same,hidden,shown") }

    /// Closed by the person: a tap outside, then a pick in the scrolled menu. Neither takes the keyboard.
    @MainActor
    func testPickerStillClosesOnATapOutsideAndOnAPick() {
        let app = launch("turns,same,hidden,shown")
        defer { app.terminate() }
        let last = openScrolledToLastAgent(app)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.2)).tap()
        XCTAssertTrue(last.waitForNonExistence(timeout: 3), "a tap outside closes the picker")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays")
        shoot(app, "closed-by-tap-outside")

        picker(app).tap()
        let own = row(app, "Claude Code")
        XCTAssertTrue(own.waitForExistence(timeout: 5), "the picker opens again\n\(app.debugDescription)")
        own.tap()
        let sonnet = app.buttons["Sonnet 5.5"].firstMatch
        XCTAssertTrue(sonnet.waitForExistence(timeout: 5), "the agent's models open\n\(app.debugDescription)")
        sonnet.tap()
        XCTAssertTrue(sonnet.waitForNonExistence(timeout: 3), "a pick closes the picker")
        let picked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH 'Sonnet 5.5'"), object: picker(app))
        XCTAssertEqual(XCTWaiter().wait(for: [picked], timeout: 5), .completed, "the pick shows: \(String(describing: picker(app).value))")
        shoot(app, "closed-by-pick")
    }

    // MARK: Helpers

    @MainActor
    private func holdsStill(_ churn: String) {
        let app = launch(churn)
        defer { app.terminate() }
        let last = openScrolledToLastAgent(app)
        shoot(app, "scrolled")
        let start = last.frame
        var seen: [String] = []
        let end = Date().addingTimeInterval(4)
        while Date() < end {
            let now = last.exists ? last.frame : .null
            if now != start {
                shoot(app, "moved")
                seen.append(now.isNull ? "gone" : "\(now)")
            }
            pause(0.1)
        }
        shoot(app, "after-4s")
        XCTAssertTrue(seen.isEmpty, "the last agent's row was at \(start), untouched it went to \(seen.prefix(4)) (churn: \(churn))")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up under the menu")
    }

    @MainActor
    private func launch(_ churn: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_PICKER_CHURN"] = churn
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-tab",
                                "-cmuxMobile.settings.appearance", "dark"]
        app.launch()
        return app
    }

    /// The picker open over the keyboard, scrolled to its last agent and at rest.
    @MainActor
    private func openScrolledToLastAgent(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["chat.composer.field"].firstMatch
        let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(collapsed.waitForExistence(timeout: 30) || field.exists, "the composer\n\(app.debugDescription)")
        if collapsed.exists { collapsed.tap() } else { field.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard\n\(app.debugDescription)")
        XCTAssertTrue(picker(app).waitForExistence(timeout: 10), "the picker\n\(app.debugDescription)")
        pause(1)
        picker(app).tap()
        let first = row(app, "Codex")
        XCTAssertTrue(first.waitForExistence(timeout: 5), "the picker's agents\n\(app.debugDescription)")
        pause(0.5)
        shoot(app, "opened")
        let last = row(app, Self.lastAgent)
        let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: first.frame.midX, dy: picker(app).frame.minY - 60))
        for _ in 0 ..< 12 {
            if last.exists, last.isHittable { break }
            from.press(forDuration: 0.02, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -220)))
        }
        // One more: against the list's end, so its bounce is over before the row's place is read.
        from.press(forDuration: 0.02, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -120)))
        pause(1)
        XCTAssertTrue(last.exists, "the menu never reached its last agent\n\(app.debugDescription)")
        return last
    }

    /// The last agent of `AgentBrandCatalog.agents`, the demo Mac's list.
    private static let lastAgent = "mux"

    @MainActor
    private func picker(_ app: XCUIApplication) -> XCUIElement { app.buttons["agentChat.composer.model"].firstMatch }

    /// An agent's row, by label: a menu's rows reach XCUITest without their identifiers.
    @MainActor
    private func row(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "(label == %@ OR label BEGINSWITH %@) AND identifier != 'agentChat.composer.model'", name, "\(name),")).firstMatch
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
