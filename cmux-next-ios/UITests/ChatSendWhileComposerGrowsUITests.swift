import XCTest

/// TestFlight cmux INTERNAL 1.2.0 (20261210194441) aborted on Aziz's iPhone 17 Pro Max (2026-12-10,
/// SIGABRT, `AG::precondition_failure` in `AG::Graph::value_set`) on a tap on Send, 64 ms after the
/// last key of a draft, with the reader scrolled up: Send hid Jump to bottom inside `withAnimation`,
/// SwiftUI drew the growing composer's next frame inside that write, and the frame's drawn-height
/// report wrote the button's state again, inside SwiftUI's graph update
/// (`ChatGraphUpdateWriteTests` has the chain).
///
/// An XCUITest tap waits for the app to go idle, so it would land only after the composer holds
/// still: `-cmux-mobile-send-mid-grow` has the app run Send's own action 120 ms after a new line
/// is typed, while the composer still grows. Before the fix the app is gone after it.
final class ChatSendWhileComposerGrowsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testSendWhileTheComposerGrowsScrolledUpKeepsTheAppRunning() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-chat", "-cmux-mobile-send-mid-grow"]
        app.launch()
        defer { app.terminate() }

        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "chat composer field\n\(app.debugDescription)")
        if !app.keyboards.firstMatch.exists { field.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up")
        let jump = app.buttons["Jump to bottom"].firstMatch

        // Three rounds: each scrolls up, types a draft and ends it with a new line; the app sends
        // it while the composer grows.
        for round in 1...3 {
            field.typeText("draft \(round)")
            // Scroll up with a drag that stays above the composer (one that reaches it takes the
            // keyboard down).
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
            XCTAssertTrue(jump.waitForExistence(timeout: 10), "round \(round): scrolled away from the newest turn")
            attach(app, "round-\(round)-1-scrolled-up-with-a-draft")

            field.typeText("\n")
            // Sent: the reader is brought to the prompt and Jump to bottom leaves. On the broken
            // build the app aborts here.
            XCTAssertTrue(jump.waitForNonExistence(timeout: 5), "round \(round): Send brought the reader to the newest turn")
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            XCTAssertEqual(app.state, .runningForeground, "round \(round): the app is still running after Send")
            XCTAssertTrue(app.navigationBars.buttons["More"].firstMatch.exists, "round \(round): the chat is still on screen")
            attach(app, "round-\(round)-2-after-send")
            // Send can take the keyboard down and fold the composer: open it again for the next round.
            if !field.exists { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
            XCTAssertTrue(field.waitForExistence(timeout: 10), "round \(round): the composer opens again")
            if !app.keyboards.firstMatch.exists { field.tap() }
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "round \(round): the keyboard comes up again")
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
