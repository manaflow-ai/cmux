import XCTest

/// Issue 89369: in an active chat with the keyboard up, the composer's agent picker flashed, jumped back
/// to its first row and sometimes closed while its rows were scrolled. The picker's data changed while it
/// was open (`CMUX_MOBILE_MOCK_PICKER_CHURN`, `MockAgentSession+PickerChurn`) and SwiftUI replaced the open
/// menu's content. Here the menu is scrolled to its end and then left alone for four seconds of streaming:
/// it may only go where it is dragged, and at rest no row may move. The menu still closes when
/// the person closes it.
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
        openScrolledToTheEnd(app)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.2)).tap()
        XCTAssertTrue(row(app, Self.agents.last!).waitForNonExistence(timeout: 3), "a tap outside closes the picker")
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
        openScrolledToTheEnd(app)
        shoot(app, "scrolled")
        let start = agentRows(app)
        let end = Date().addingTimeInterval(4)
        while Date() < end {
            let now = agentRows(app)
            if now != start { shoot(app, "moved") }
            XCTAssertEqual(now, start, "the untouched menu's rows moved (churn: \(churn))")
        }
        shoot(app, "after-4s")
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

    /// The picker open over the keyboard, scrolled by drags to its end and at rest. A drag only ever moves
    /// the list on, so a list found further back than before jumped.
    @MainActor
    private func openScrolledToTheEnd(_ app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"].firstMatch
        let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(collapsed.waitForExistence(timeout: 30) || field.exists, "the composer\n\(app.debugDescription)")
        if collapsed.exists { collapsed.tap() } else { field.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard\n\(app.debugDescription)")
        XCTAssertTrue(picker(app).waitForExistence(timeout: 10), "the picker\n\(app.debugDescription)")
        pause(1)
        opener(app).tap()
        XCTAssertTrue(row(app, Self.agents[0]).waitForExistence(timeout: 5), "the picker's agents\n\(app.debugDescription)")
        pause(0.5)
        shoot(app, "opened")
        let opened = agentRows(app)
        let x = opened[0]?.midX ?? app.frame.midX
        // Inside the menu: from its lowest row up to its first agent.
        let low = min(opened.values.map(\.midY).max() ?? 0, app.keyboards.firstMatch.frame.minY - 60)
        let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: low))
        var before = opened
        var scrolled: CGFloat = 0
        for drag in 1 ... 16 {
            // The finger stops before it lifts, so a drag moves the list by its own length, with no fling.
            from.press(forDuration: 0.01, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -170)), withVelocity: .fast, thenHoldForDuration: 0.1)
            pause(1)
            let rows = agentRows(app)
            if rows.isEmpty { shoot(app, "closed-while-scrolling") }
            XCTAssertFalse(rows.isEmpty, "the menu closed by itself after drag \(drag)")
            let moved = travel(from: before, to: rows)
            if moved < 0 || (drag == 1 && moved == 0) { shoot(app, "jumped-back") }
            XCTAssertGreaterThanOrEqual(moved, 0, "the menu, scrolled by \(scrolled) pt, jumped back after drag \(drag)")
            if drag == 1 { XCTAssertGreaterThan(moved, 0, "the menu was back at its first row a second after it was scrolled") }
            scrolled += moved
            before = rows
            // A drag that no longer moves the list: its end, with the last agent on screen.
            if moved == 0 {
                XCTAssertNotNil(rows[Self.agents.count - 1], "the list ends before its last agent: \(rows)")
                return
            }
        }
        shoot(app, "end-not-reached")
        XCTFail("sixteen drags did not reach the list's end, scrolled by \(scrolled) pt: \(agentRows(app))")
    }

    /// How far up the list went between two readings, by a row both have.
    private func travel(from: [Int: CGRect], to: [Int: CGRect]) -> CGFloat {
        guard let place = from.keys.first(where: { to[$0] != nil }), let old = from[place], let new = to[place] else {
            XCTFail("no agent is in both readings: \(from.keys.sorted()), then \(to.keys.sorted())")
            return 0
        }
        return old.minY - new.minY
    }

    /// `AgentBrandCatalog.agents` without the chat's own: the demo Mac's list, in the menu's order.
    private static let agents = [
        "Codex", "ChatGPT", "OpenCode", "Pi", "oh-my-pi", "Hermes Agent", "DeepSeek",
        "Antigravity", "Cursor", "Amp", "GitHub Copilot", "Grok", "Kiro", "Factory Droid",
        "Qoder", "Kimi", "Muse Code", "CodeBuddy", "Rovo Dev", "goose", "Aider",
        "Qwen Code", "Campfire", "Prime Intellect", "Vercel AI Gateway", "mux",
    ]

    /// Where each agent's row is now, by its place in ``agents``, all read at one moment.
    @MainActor
    private func agentRows(_ app: XCUIApplication) -> [Int: CGRect] {
        guard let root = try? app.snapshot() else { return [:] }
        var rows: [Int: CGRect] = [:]
        func visit(_ element: any XCUIElementSnapshot) {
            if element.elementType == .button, element.identifier != "agentChat.composer.model",
               let place = Self.agents.firstIndex(of: element.label), rows[place] == nil {
                rows[place] = element.frame.integral
            }
            element.children.forEach(visit)
        }
        visit(root)
        return rows
    }

    /// What opens the menu under test.
    @MainActor
    private func opener(_ app: XCUIApplication) -> XCUIElement { picker(app) }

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
