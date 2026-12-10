import XCTest

/// The shipping sheet, store and navigation callbacks with DEBUG gallery race RPCs. These tests
/// never start agents; their screenshots include compose, results and cleanup recovery.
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
            // The native title menu exposes the label but does not forward the SwiftUI identifier.
            let entry = app.buttons["Model race"]
            XCTAssertTrue(entry.waitForExistence(timeout: 5), app.debugDescription)
            entry.tap()

            let start = app.buttons["chat.race.start"]
            XCTAssertTrue(start.waitForExistence(timeout: 10))
            XCTAssertFalse(start.isEnabled, "an empty race cannot start")
            capture(app, "model-race__compose-empty__\(look)")

            let prompt = app.textViews["chat.race.prompt"]
            XCTAssertTrue(prompt.exists)
            let form = app.collectionViews.containing(.button, identifier: "chat.race.start").firstMatch
            XCTAssertTrue(form.exists, app.debugDescription)
            prompt.tap()
            dismissKeyboardIntro(app)
            prompt.typeText("Compare retry strategies.")
            XCTAssertFalse(start.isEnabled, "a prompt alone cannot start")

            let claude = app.switches["Claude · Opus 5.5"]
            setSwitch(claude, on: true, in: app, form: form)
            XCTAssertFalse(start.isEnabled, "one model cannot start")
            let codex = app.switches["Codex · GPT-5.5 Codex"]
            setSwitch(codex, on: true, in: app, form: form)
            XCTAssertFalse(start.isEnabled, "two models still need a reviewer")

            let reviewer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reviewer")).firstMatch
            reveal(reviewer, in: app, form: form)
            reviewer.tap()
            let choice = app.buttons["Claude · Opus 5.5"]
            XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
            choice.tap()
            enabled(start, is: true)

            setSwitch(claude, on: false, in: app, form: form, upward: false)
            enabled(start, is: false)
            setSwitch(claude, on: true, in: app, form: form, upward: false)
            enabled(start, is: true)
            reveal(start, in: app, form: form)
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
    func testFailedRaceCanBeCancelledToStopRetainedSessions() {
        let app = launch("failed", look: "dark")
        defer { app.terminate() }
        openRecent(app)
        XCTAssertTrue(app.staticTexts["Failed"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["The candidate could not finish."].firstMatch.exists)
        capture(app, "model-race__failed__dark")
        cancel(app, look: "failed-dark")
    }

    @MainActor
    func testCancelledRaceOffersRetryUntilCleanupCompletes() {
        let app = launch("cleanup", look: "dark")
        defer { app.terminate() }
        openRecent(app)
        XCTAssertTrue(app.staticTexts["Cancelled"].firstMatch.waitForExistence(timeout: 5))
        let retry = app.buttons["chat.race.cancel"]
        reveal(retry, in: app)
        XCTAssertEqual(retry.label, "Retry")
        capture(app, "model-race__cleanup-retry__dark")
        retry.tap()
        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        capture(app, "model-race__cleanup-complete__dark")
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
        let reply = app.staticTexts["Candidate session \(id)."]
        XCTAssertTrue(reply.waitForExistence(timeout: 10),
                      "the race must open the selected candidate's actual chat screen\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["chat.race.winner"].exists, "the result sheet must dismiss on navigation")
    }

    @MainActor
    private func setSwitch(_ row: XCUIElement, on: Bool, in app: XCUIApplication,
                           form: XCUIElement, upward: Bool = true) {
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        // The SwiftUI row carries the label and value. The nested UISwitch receives the tap.
        let knob = row.switches.firstMatch
        if knob.exists, knob.frame != row.frame {
            reveal(knob, in: app, form: form, upward: upward)
            knob.tap()
        } else {
            reveal(row, in: app, form: form, upward: upward)
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
        XCTAssertEqual(row.value as? String, on ? "1" : "0", "the \(row.label) switch did not change")
    }

    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication,
                        form: XCUIElement? = nil, upward: Bool = true) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), app.debugDescription)
        for _ in 0..<6 where !element.isHittable {
            // Avoid the prompt's TextEditor and the keyboard's raised glass edge.
            let collection = form ?? app.collectionViews.firstMatch
            let frame = collection.exists ? collection.frame : app.frame.insetBy(dx: 0, dy: 100)
            let keyboard = app.keyboards.firstMatch
            let top = max(frame.minY + 24, app.frame.minY + 100)
            let bottom = min(frame.maxY - 24, keyboard.exists ? keyboard.frame.minY - 56 : frame.maxY - 24)
            guard bottom - top > 40 else {
                XCTFail("the Form has no visible scrolling area\n\(app.debugDescription)")
                return
            }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = (form == nil ? frame.midX : frame.minX + 28) - app.frame.minX
            let high = origin.withOffset(CGVector(dx: x, dy: top - app.frame.minY))
            let low = origin.withOffset(CGVector(dx: x, dy: bottom - app.frame.minY))
            if upward { low.press(forDuration: 0.05, thenDragTo: high) }
            else { high.press(forDuration: 0.05, thenDragTo: low) }
        }
        XCTAssertTrue(element.isHittable, app.debugDescription)
    }

    @MainActor
    private func dismissKeyboardIntro(_ app: XCUIApplication) {
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                return
            }
        }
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
