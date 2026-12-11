import XCTest

/// Wording the I35 agent chat audit found wrong, read off the DEBUG agent chat gallery (the
/// shipping transcript and composer, a mock agent): the paused queue's note printed the agent's
/// raw error JSON, Codex's dropped stream printed its URL, and a failed edit read "Edited".
final class AgentChatAuditCopyUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testPausedQueueNoteIsPlainWords() {
        let app = launch("queue-paused")
        let note = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Paused after")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 10), "no paused-queue note")
        shot(app, "audit-copy__queue-paused")
        XCTAssertFalse(note.label.contains("{"), "the note shows raw JSON: \(note.label)")
        XCTAssertFalse(note.label.contains("API Error"), "the note shows the raw error: \(note.label)")
        XCTAssertEqual(note.label, "Paused after an error: Claude is rate limited or out of capacity.")
    }

    /// At AX5 the note's reason and Resume sat side by side: "Pause d aft…" and "Re-su-me", one
    /// syllable a line. Resume now goes under the reason, on one line.
    @MainActor
    func testPausedQueueNoteStacksAtAX5() {
        for look in ["light", "dark"] {
            let app = launch("queue-paused", look: look, category: "UICTContentSizeCategoryAccessibilityXXXL")
            let note = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Paused after")).firstMatch
            let resume = app.buttons["chat.queue.resume"]
            XCTAssertTrue(note.waitForExistence(timeout: 10), "\(look): no paused-queue note at AX5")
            XCTAssertTrue(resume.waitForExistence(timeout: 5), "\(look): no Resume at AX5")
            shot(app, "audit-copy__queue-paused__ax5__\(look)")
            XCTAssertGreaterThanOrEqual(resume.frame.minY, note.frame.maxY - 1, "\(look): Resume sits beside the reason: \(resume.frame) vs \(note.frame)")
            XCTAssertGreaterThan(resume.frame.width, resume.frame.height, "\(look): Resume wraps a syllable a line: \(resume.frame)")
            app.terminate()
        }
    }

    @MainActor
    func testCodexDroppedStreamReadsAsUnreachable() {
        let app = launch("failed-codex")
        let sentence = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Codex could not reach its server.")).firstMatch
        shot(app, "audit-copy__failed-codex")
        XCTAssertTrue(sentence.waitForExistence(timeout: 10), "the card does not say Codex could not reach its server")
        let url = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "error sending request for url")).firstMatch
        XCTAssertFalse(url.exists && url.isHittable, "the card's sentence shows the raw URL error")
    }

    @MainActor
    func testFailedEditNeverReadsEdited() {
        let app = launch("edit-failed")
        let failed = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Couldn't edit")).firstMatch
        shot(app, "audit-copy__edit-failed")
        XCTAssertTrue(failed.waitForExistence(timeout: 10), "the failed edit's row does not say Couldn't edit")
        let edited = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES %@", "^Edited[,]? dial\\.rs.*")).firstMatch
        XCTAssertFalse(edited.exists, "the failed edit's row still reads Edited dial.rs")
    }

    @MainActor
    private func launch(_ id: String, look: String = "light", category: String? = nil) -> XCUIApplication {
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
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
