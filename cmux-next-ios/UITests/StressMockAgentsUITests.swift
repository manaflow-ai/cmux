import XCTest

/// The phone's stress fleet (Settings > Developer > Stress, the `stress.mockAgents` switch):
/// 500 seeded workspaces over two Macs' lists and their sidebar groups, kept busy, then one of
/// their chats: a waiting approval, a transcript of Codex turns (reasoning, commands, edits with
/// diffs, web searches, a plan, a failed turn) that keeps running turns of its own, in light and
/// dark; and the Settings control that seeds and clears them
/// (`cmux-next-ios-sim.sh test ui=StressMockAgentsUITests video`).
final class StressMockAgentsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testFiveHundredCodexWorkspacesLight() { listAndChat("light") }
    @MainActor func testFiveHundredCodexWorkspacesDark() { listAndChat("dark") }
    @MainActor func testSettingsSeedsAndClearsLight() { settings("light") }
    @MainActor func testSettingsSeedsAndClearsDark() { settings("dark") }

    @MainActor
    private func launch(_ appearance: String, seed: Int?, tab: String, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let seed {
            app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "\(seed)"
            app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "8"
        }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", tab,
                                "-cmuxMobile.settings.appearance", appearance, "-devswitch.stress.mockAgents", "on"] + extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// The `#NNN` row numbers on screen.
    @MainActor
    private func rowNumbers(_ app: XCUIApplication) -> Set<Int> {
        let rows = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", ".* #[0-9]{3,4}$"))
        return Set(rows.allElementsBoundByIndex.compactMap { Int($0.label.split(separator: "#").last ?? "") })
    }

    @MainActor
    private func listAndChat(_ appearance: String) {
        list(appearance)
        chat(appearance)
    }

    @MainActor
    private func list(_ appearance: String) {
        let app = launch(appearance, seed: 500, tab: "workspaces")
        defer { app.terminate() }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 40), "the Workspaces list\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", ".* #[0-9]{3}$")).firstMatch
            .waitForExistence(timeout: 20), "seeded rows\n\(app.debugDescription)")
        edgeShot(app, "STRESS-\(appearance)-list-top")
        // The list moves on its own: the same screen a few seconds later.
        pause(3)
        edgeShot(app, "STRESS-\(appearance)-list-top-3s-later")

        // Deep into the list: rows far apart in the 500 show.
        var seen = rowNumbers(app)
        for _ in 0..<14 {
            list.swipeUp(velocity: .fast)
            seen.formUnion(rowNumbers(app))
        }
        edgeShot(app, "STRESS-\(appearance)-list-deep")
        let note = "{\"rowsSeen\":\(seen.count),\"maxRow\":\(seen.max() ?? -1)}"
        edgeNote(note, "STRESS-\(appearance)-list-scroll")
        XCTAssertGreaterThan(seen.count, 60, "scrolling the list shows many seeded rows: \(note)")
        XCTAssertGreaterThan(seen.max() ?? 0, 250, "rows deep in the 500 show: \(note)")
    }

    /// A chat of the same seeded fleet, from a fresh launch: its waiting rows sit in Needs You at the
    /// top of the list. (Swiping back up from row 499 is no way there: 120 fast swipes reached 16% of
    /// the 35 pages on the fleet's iPhone 17 Pro, 2026-12-04.)
    @MainActor
    private func chat(_ appearance: String) {
        let app = launch(appearance, seed: 500, tab: "workspaces")
        defer { app.terminate() }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 40), "the Workspaces list\n\(app.debugDescription)")
        // A row asking permission opens on its approval.
        let asking = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "is asking permission")).firstMatch
        XCTAssertTrue(asking.waitForExistence(timeout: 20), "a waiting row\n\(app.debugDescription)")
        var tries = 0
        while !asking.isHittable, tries < 6 {
            list.swipeDown()
            tries += 1
        }
        asking.tap()
        let yes = app.buttons["Allow once"].firstMatch
        XCTAssertTrue(yes.waitForExistence(timeout: 30), "the chat's approval\n\(app.debugDescription)")
        pause(1.5)
        edgeShot(app, "STRESS-\(appearance)-chat-approval")

        // The transcript: older Codex turns above.
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        for step in 0..<6 {
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 360)), withVelocity: .slow, thenHoldForDuration: 0.1)
            if step == 1 || step == 4 { edgeShot(app, "STRESS-\(appearance)-chat-history-\(step)") }
        }
        // An edit's diff.
        let edit = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Edit ")).firstMatch
        if edit.exists, edit.isHittable {
            edit.tap()
            pause(1.5)
            edgeShot(app, "STRESS-\(appearance)-chat-diff")
            if app.navigationBars.buttons.firstMatch.exists { app.navigationBars.buttons.firstMatch.tap() }
        }
        // Back to the newest turn, answer the approval, and let the chat keep running turns.
        let jump = app.buttons["Jump to bottom"].firstMatch
        if jump.waitForExistence(timeout: 3) { jump.tap() }
        if yes.waitForExistence(timeout: 5), yes.isHittable { yes.tap() }
        pause(12)
        edgeShot(app, "STRESS-\(appearance)-chat-running")
    }

    @MainActor
    private func settings(_ appearance: String) {
        // The Stress section sits on Settings → Developer.
        let app = launch(appearance, seed: nil, tab: "settings", extra: ["-cmux-mobile-settings-page", "developer"])
        defer { app.terminate() }
        let seed = app.buttons["settings.stress.seed"]
        var tries = 0
        while !(seed.exists && seed.isHittable), tries < 20 {
            app.swipeUp()
            tries += 1
        }
        XCTAssertTrue(seed.exists, "the Stress section\n\(app.debugDescription)")
        // The swipes stop once Seed shows, often with the section's first rows under the bar: pull
        // the list down until its header clears the bar, so each capture shows the whole section.
        let first = app.descendants(matching: .any)["settings.stress.count"].firstMatch
        let clear = app.windows.firstMatch.frame.height * 0.22
        tries = 0
        while first.exists, first.frame.minY < clear, tries < 8 {
            // The left margin, clear of the rate slider, which a drag across would move.
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.4))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: min(clear - first.frame.minY, 300))),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
            tries += 1
        }
        edgeShot(app, "STRESS-\(appearance)-settings-empty")
        seed.tap()
        let status = app.descendants(matching: .any)["settings.stress.status"].firstMatch
        XCTAssertTrue(waitFor(status, containing: "500 stress workspaces"), "seeded\n\(app.debugDescription)")
        pause(2)
        edgeShot(app, "STRESS-\(appearance)-settings-seeded")
        app.buttons["settings.stress.clear"].tap()
        XCTAssertTrue(waitFor(status, containing: "no model"), "cleared\n\(app.debugDescription)")
        edgeShot(app, "STRESS-\(appearance)-settings-cleared")
    }

    @MainActor
    private func waitFor(_ element: XCUIElement, containing text: String) -> Bool {
        let predicate = NSPredicate { _, _ in element.exists && element.label.contains(text) }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 15) == .completed
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }
}
