import XCTest

/// Chief's failed reply says so in the app's one top toast, the toast every other screen uses
/// ("Couldn't create a workspace on …" with Retry), not a banner of Chief's own (Aziz, 2026-12-11:
/// "i dont liek this toast for chief, make sure to use the same toast we've been usign evyrwhe
/// else"). Mock Chief: `-cmux-mobile-chief-fail-next-reply` fails its first reply as the Mac's brain
/// posts a failed turn. The toast carries the title, the line under it and Try Again; it sits under
/// the navigation bar and Chief's name, never over them; Chief's old banner is gone; and Try Again
/// sends the message again. Light and dark, each state attached as a screenshot.
final class ChiefFailureToastUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAFailedReplyShowsTheSharedToastWithTryAgainLight() { walk("light") }

    @MainActor
    func testAFailedReplyShowsTheSharedToastWithTryAgainDark() { walk("dark") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let field = app.textViews["conversation.composer.text"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the message box\n\(app.debugDescription)")
        let messages = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message."))
        _ = messages.firstMatch.waitForExistence(timeout: 10)
        let draft = "Failure toast check \(look)"
        field.tap()
        field.typeText(draft)
        let send = app.buttons["conversation.composer.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "\(look): Send\n\(app.debugDescription)")
        send.tap()
        let agree = app.alerts.buttons["Agree and Send"].firstMatch
        if agree.waitForExistence(timeout: 2) { agree.tap() }

        // Chief's reply fails: its title shows (the old banner's or the toast's), and the
        // transcript ends in the failed reply's sentence, which stays as it was.
        let title = app.staticTexts.matching(NSPredicate(format: "label == %@", "Chief didn't finish")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 20), "\(look): Chief's reply failed\n\(app.debugDescription)")
        let inline = messages.matching(NSPredicate(format: "label CONTAINS %@", "Chief couldn't finish this reply.")).firstMatch
        XCTAssertTrue(inline.waitForExistence(timeout: 5), "\(look): the failed reply's sentence\n\(app.debugDescription)")

        // The shared toast: its title, the line under it and Try Again, not Chief's own banner.
        let action = app.descendants(matching: .any)["toast.action"].firstMatch
        let shown = action.waitForExistence(timeout: 5)
        attach(app, "\(look)-1-failed-reply")
        XCTAssertTrue(shown, "\(look): the app's toast with Try Again (toast.action)\n\(app.debugDescription)")
        XCTAssertEqual(action.label, "Try Again", "\(look): the toast's button")
        XCTAssertTrue(title.exists, "\(look): the toast's title\n\(app.debugDescription)")
        let detail = app.descendants(matching: .any)["toast.detail"].firstMatch
        XCTAssertTrue(detail.exists, "\(look): the toast's second line\n\(app.debugDescription)")
        XCTAssertEqual(detail.label, "Send your last message again.")
        XCTAssertFalse(app.descendants(matching: .any)["chief.failure.bar"].exists, "\(look): Chief's own banner is gone")

        // Under Chief's header (its name capsule) and any navigation bar shown, as a workspace page's
        // toast sits under its bar. The Chief page draws its own header and may hide the system bar.
        let name = app.buttons.matching(identifier: "conversation.header.name").firstMatch
        XCTAssertTrue(name.exists, "\(look): Chief's name\n\(app.debugDescription)")
        XCTAssertGreaterThanOrEqual(title.frame.minY, name.frame.maxY, "\(look): the toast \(title.frame) is over Chief's name \(name.frame)")
        let bar = app.navigationBars.firstMatch
        if bar.exists, !bar.frame.isEmpty {
            XCTAssertGreaterThanOrEqual(title.frame.minY, bar.frame.maxY, "\(look): the toast \(title.frame) is on the bar \(bar.frame)")
        }

        // Try Again sends the message the failed turn answered, again; the toast goes.
        action.tap()
        let mine = messages.matching(NSPredicate(format: "label CONTAINS %@", draft))
        let resent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in mine.count >= 2 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resent], timeout: 15), .completed,
                       "\(look): Try Again sends the message again\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["toast.action"].exists, "\(look): the toast is gone after Try Again")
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
