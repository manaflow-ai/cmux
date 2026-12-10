import XCTest

/// The shipping sheet, store and navigation callbacks with DEBUG gallery race RPCs. These tests
/// never start agents; their screenshots cover compose, running, reviewing and completed states.
final class AgentModelRaceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testComposeRequiresPromptTwoModelsAndReviewerThenStartsAndCancels() {
        for look in ["light", "dark"] {
            let app = launch("compose", look: look)
            defer { app.terminate() }
            let title = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Claude in cmux")).firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 10), app.debugDescription)
            title.tap()
            let entry = app.buttons["chat.race.open"]
            XCTAssertTrue(entry.waitForExistence(timeout: 5))
            entry.tap()

            let start = app.buttons["chat.race.start"]
            XCTAssertTrue(start.waitForExistence(timeout: 10))
            XCTAssertFalse(start.isEnabled, "an empty race cannot start")
            capture(app, "model-race__compose-empty__\(look)")

            let prompt = app.textViews["chat.race.prompt"]
            XCTAssertTrue(prompt.exists)
            prompt.tap()
            prompt.typeText("Compare retry strategies.")
            XCTAssertFalse(start.isEnabled, "a prompt alone cannot start")

            let claude = app.switches["Claude · Opus 5.5"]
            reveal(claude, in: app)
            claude.tap()
            XCTAssertFalse(start.isEnabled, "one model cannot start")
            let codex = app.switches["Codex · GPT-5.5 Codex"]
            reveal(codex, in: app)
            codex.tap()
            XCTAssertFalse(start.isEnabled, "two models still need a reviewer")

            let reviewer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reviewer")).firstMatch
            reveal(reviewer, in: app)
            reviewer.tap()
            let choice = app.buttons["Claude · Opus 5.5"]
            XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
            choice.tap()
            enabled(start, is: true)

            reveal(claude, in: app, upward: false)
            claude.tap()
            enabled(start, is: false)
            claude.tap()
            enabled(start, is: true)
            reveal(start, in: app)
            capture(app, "model-race__compose-ready__\(look)")
            start.tap()

            XCTAssertTrue(app.staticTexts["Running"].firstMatch.waitForExistence(timeout: 10))
            capture(app, "model-race__running__\(look)")
            cancel(app, look: look)
        }
    }

    @MainActor
    func testReviewingCanBeCancelled() {
        let app = launch("reviewing", look: "dark")
        defer { app.terminate() }
        openRecent(app)
        XCTAssertTrue(app.staticTexts["Reviewing"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Use a bounded retry with jitter."].firstMatch.exists)
        capture(app, "model-race__reviewing__dark")
        cancel(app, look: "reviewing-dark")
    }

    @MainActor
    func testCompletedWinnerOpensTheWinningSession() {
        for look in ["light", "dark"] {
            let app = launch("completed", look: look)
            defer { app.terminate() }
            openRecent(app)
            XCTAssertTrue(app.staticTexts["The bounded retry handles the failure with fewer moving parts."].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["chat.race.cancel"].exists, "a completed race cannot be cancelled")
            let winner = app.buttons["chat.race.winner"]
            XCTAssertTrue(winner.exists)
            capture(app, "model-race__completed__\(look)")
            winner.tap()
            openedSession("gallery-race-completed-session-1", in: app)
            capture(app, "model-race__winner-chat__\(look)")
        }
    }

    @MainActor
    func testCandidateOpensItsOwnSession() {
        let app = launch("completed", look: "light")
        defer { app.terminate() }
        openRecent(app)
        let candidate = app.buttons["chat.race.candidate.gallery-race-completed-candidate-2"]
        reveal(candidate, in: app)
        candidate.tap()
        openedSession("gallery-race-completed-session-2", in: app)
        capture(app, "model-race__candidate-chat__light")
    }

    @MainActor
    private func launch(_ state: String, look: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        let id = "model-race-\(state)"
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery", id, "-cmux-mobile-gallery-appearance", look]
        // Picker names in these fixtures are fixed; pin the app's strings to match the assertions.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.\(id)"].waitForExistence(timeout: 30), app.debugDescription)
        return app
    }

    @MainActor
    private func openRecent(_ app: XCUIApplication) {
        let recent = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Compare two retry strategies and choose the simpler one.")).firstMatch
        reveal(recent, in: app)
        recent.tap()
    }

    @MainActor
    private func cancel(_ app: XCUIApplication, look: String) {
        let cancel = app.buttons["chat.race.cancel"]
        reveal(cancel, in: app)
        cancel.tap()
        XCTAssertTrue(app.staticTexts["Cancelled"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(cancel.exists)
        capture(app, "model-race__cancelled__\(look)")
    }

    @MainActor
    private func openedSession(_ id: String, in app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.\(id)"].waitForExistence(timeout: 10),
                      "the race must open the selected candidate's actual chat screen\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Candidate session \(id)."].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["chat.race.winner"].exists, "the result sheet must dismiss on navigation")
    }

    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, upward: Bool = true) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), app.debugDescription)
        for _ in 0..<6 where !element.isHittable {
            if upward { app.swipeUp() } else { app.swipeDown() }
        }
        XCTAssertTrue(element.isHittable, app.debugDescription)
    }

    @MainActor
    private func enabled(_ element: XCUIElement, is value: Bool) {
        let predicate = NSPredicate(format: "enabled == %@", NSNumber(value: value))
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: 5)
        XCTAssertEqual(result, .completed, "start eligibility did not update")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
