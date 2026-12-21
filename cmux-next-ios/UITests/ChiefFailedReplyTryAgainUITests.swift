import XCTest

/// A failed Chief reply says so once, in its row of the transcript ("Chief couldn't finish this
/// reply."), with Try Again right under it; no top toast repeats it (Aziz, 2026-12-17: "i dont like
/// this chief didnt finish toast, it's redundant information"). Mock Chief:
/// `-cmux-mobile-chief-fail-next-reply` fails its first reply as the Mac's brain posts a failed turn.
/// Try Again under the reply sends the message again and goes. Light and dark, each state attached
/// as a screenshot.
final class ChiefFailedReplyTryAgainUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAFailedReplyOffersTryAgainInlineWithNoToastLight() { walk("light") }

    @MainActor
    func testAFailedReplyOffersTryAgainInlineWithNoToastDark() { walk("dark") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let field = app.textViews["conversation.composer.text"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the message box\n\(app.debugDescription)")
        let messages = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message."))
        _ = messages.firstMatch.waitForExistence(timeout: 10)
        let draft = "Failed reply check \(look)"
        field.tap()
        field.typeText(draft)
        let send = app.buttons["conversation.composer.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "\(look): Send\n\(app.debugDescription)")
        send.tap()
        let agree = app.alerts.buttons["Agree and Send"].firstMatch
        if agree.waitForExistence(timeout: 2) { agree.tap() }

        // Chief's reply fails: the transcript ends in the failed reply's sentence, with Try Again under it.
        let inline = messages.matching(NSPredicate(format: "label CONTAINS %@", "Chief couldn't finish this reply.")).firstMatch
        XCTAssertTrue(inline.waitForExistence(timeout: 20), "\(look): the failed reply's sentence\n\(app.debugDescription)")
        let tryAgain = app.buttons["conversation.message.action"].firstMatch
        let offered = tryAgain.waitForExistence(timeout: 5)
        pause(1)
        attach(app, "\(look)-1-failed-reply")
        XCTAssertTrue(offered, "\(look): Try Again under the failed reply\n\(app.debugDescription)")
        XCTAssertEqual(tryAgain.label, "Try Again", "\(look): the reply's button")
        let bubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "conversation.bubble.", "Chief couldn't finish this reply."))
            .firstMatch
        XCTAssertTrue(bubble.exists, "\(look): the failed reply's bubble\n\(app.debugDescription)")
        XCTAssertGreaterThanOrEqual(tryAgain.frame.midY, bubble.frame.maxY - 4, "\(look): Try Again \(tryAgain.frame) sits under the reply \(bubble.frame)")
        XCTAssertLessThan(tryAgain.frame.minY, bubble.frame.maxY + 40, "\(look): Try Again \(tryAgain.frame) sits right under the reply \(bubble.frame)")
        XCTAssertLessThan(abs(tryAgain.frame.minX - bubble.frame.minX), 40, "\(look): Try Again \(tryAgain.frame) lines up with the reply \(bubble.frame)")

        // No toast says it again: neither the shared toast nor its old title.
        XCTAssertFalse(app.descendants(matching: .any)["toast.action"].exists, "\(look): no toast's Try Again\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["toast.detail"].exists, "\(look): no toast's second line")
        XCTAssertFalse(app.staticTexts["Chief didn't finish"].exists, "\(look): no \"Chief didn't finish\" toast")
        XCTAssertFalse(app.descendants(matching: .any)["chief.failure.bar"].exists, "\(look): no banner of Chief's own")

        // Try Again sends the message the failed turn answered, again; the button goes.
        tryAgain.tap()
        let mine = messages.matching(NSPredicate(format: "label CONTAINS %@", draft))
        let resent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in mine.count >= 2 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resent], timeout: 15), .completed,
                       "\(look): Try Again sends the message again\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["conversation.message.action"].exists, "\(look): Try Again is gone once tapped")
        pause(1)
        attach(app, "\(look)-2-tried-again")
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // Chief's AI sharing was agreed to before, so a send goes out at once.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-tab", "chief",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.chief.aiSharingConsent", "YES",
                                "-cmux-mobile-chief-fail-next-reply"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
