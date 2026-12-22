import XCTest

/// Chief's reply thread behaves like Messages' (verify/imsg-replies): the
/// thread is its own transcript, so my reply in it shows its delivery
/// status even though the main transcript, where Chief wrote after it,
/// shows none; the send button reads "Send Reply" while replying; and a
/// sent reply joins the open thread, which stays open in reply mode. Real
/// touches on the mock Chief (mock sign-in): its history has my "🙌 thanks"
/// (read) replying to Chief's TabsKit message, with Chief's heads-up after.
final class ReplyThreadUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testReplyThreadShowsItsOwnStatusAndSendsAReply() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open"]
        app.launch()

        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        // Chief's message after mine takes the status away in the main transcript.
        let reply = app.cells["conversation.message.msg_local_7"]
        XCTAssertTrue(reply.waitForExistence(timeout: 10), "my \"🙌 thanks\" reply\n\(app.debugDescription)")
        XCTAssertFalse(reply.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Read")).firstMatch.exists,
                       "no status under my reply in the main transcript")
        // Right under the message it answers it draws no quote (thread blocks, 2026-11-04), so a
        // swipe on it opens the thread.
        swipeToReply(reply, from: 0.72)
        let thread = app.otherElements["conversation.replyThread"]
        XCTAssertTrue(thread.waitForExistence(timeout: 5), "the reply thread opens")
        // In the thread my reply is the last message: Messages shows its status there.
        let status = thread.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Read")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5), "my message in the thread keeps its status\n\(thread.debugDescription)")
        attach(app, "thread")

        let send = app.buttons["conversation.composer.send"]
        if !field.hasKeyboardFocus { field.tap() }
        field.typeText("On it")
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertEqual(send.label, "Send Reply", "the send button names what it sends while replying")
        attach(app, "draft")

        send.tap()
        let sent = thread.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "On it")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5), "the reply joins the open thread\n\(thread.debugDescription)")
        XCTAssertTrue(thread.exists, "the thread stays open after a reply is sent")
        // Reply mode keeps the header's X (XCUITest doesn't expose a text view's placeholder).
        XCTAssertEqual(app.buttons["conversation.header.trailing"].label, "Close", "the composer stays in reply mode")
        attach(app, "sent")
    }

    /// Lawrence, 2026-12-20, a recording on an iPhone Duo: they swiped Chief's second message, itself
    /// a reply in a thread, typed and sent, and the thread never showed what they sent. The mock's
    /// history has the same shape: Chief's "Started Claude…" answers my request inline, and here I
    /// answer that answer, twice.
    @MainActor
    func testAReplyToAReplyShowsInTheOpenThread() throws {
        for dark in [false, true] {
            let look = dark ? "dark" : "light"
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                    "-cmuxMobile.settings.appearance", look]
            app.launch()
            let field = app.textViews["conversation.composer.text"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
            let answer = app.cells["conversation.message.msg_local_5"]
            reveal(answer, above: field, in: app)
            swipeToReply(answer, from: 0.3)
            let thread = app.otherElements["conversation.replyThread"]
            XCTAssertTrue(thread.waitForExistence(timeout: 5), "the reply thread opens\n\(app.debugDescription)")
            for text in ["Nested reply one", "Nested reply two"] {
                if !field.hasKeyboardFocus { field.tap() }
                field.typeText(text)
                app.buttons["conversation.composer.send"].tap()
                let sent = thread.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
                let shown = sent.waitForExistence(timeout: 5)
                attach(app, "nested-\(look)-\(text.hasSuffix("one") ? "first" : "second")")
                XCTAssertTrue(shown, "\(text) joins the open thread\n\(thread.debugDescription)")
                XCTAssertTrue(sent.isHittable, "\(text) is not under the header, the composer or the keyboard")
                XCTAssertLessThanOrEqual(sent.frame.maxY, field.frame.minY, "\(text) sits above the field")
            }
            app.terminate()
        }
    }

    /// A right swipe that starts on the row's bubble, `x` across the row.
    @MainActor
    private func swipeToReply(_ cell: XCUIElement, from x: CGFloat) {
        let start = cell.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 150, dy: 0)),
                    withVelocity: .default, thenHoldForDuration: 0.1)
    }

    /// Scrolls the transcript back until `cell` is on screen above the composer.
    @MainActor
    private func reveal(_ cell: XCUIElement, above field: XCUIElement, in app: XCUIApplication) {
        let transcript = app.collectionViews.firstMatch
        for _ in 0..<12 {
            if cell.exists, cell.isHittable, cell.frame.midY > 120, cell.frame.maxY < field.frame.minY { return }
            transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                .press(forDuration: 0.01, thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)))
        }
        XCTAssertTrue(cell.exists && cell.isHittable, "\(cell.identifier) on screen\n\(app.debugDescription)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

private extension XCUIElement {
    var hasKeyboardFocus: Bool { (value(forKey: "hasKeyboardFocus") as? Bool) ?? false }
}
