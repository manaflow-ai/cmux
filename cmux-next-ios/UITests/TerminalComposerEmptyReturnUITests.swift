import XCTest

/// SPEC 10.2: with nothing typed, the composer's send circle over a full-screen app is Return and
/// sends a bare Return (a coding agent's permission menu, "Press Enter to continue", a pager). The
/// classic-parity composer (2026-10-26) dimmed it whenever the draft was empty, so the composer page
/// had no one-tap Return over Claude Code's "Do you want to proceed?" (T13, 2026-12-05). At a shell
/// prompt an empty send stays off (classic parity), where the key row's ⏎ is the bare Return.
///
/// The `ws-terminal-idle` demo's mock shell runs `claude` on the alternate screen; Escape leaves it.
final class TerminalComposerEmptyReturnUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor
    func testEmptySendIsReturnOverAFullScreenAppDark() throws {
        try walk(look: "dark", appearance: .dark)
    }

    @MainActor
    func testEmptySendIsReturnOverAFullScreenAppLight() throws {
        try walk(look: "light", appearance: .light)
    }

    @MainActor
    private func walk(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The prompt at once (no scripted intro commands that would take the typed line).
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle", "-cmux-mobile-term-no-intro"]
        app.launch()
        let field = app.textViews["terminal.composer.field"]
        let send = app.buttons["terminal.composer.send"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the terminal page shows its composer")
        // At the shell prompt, empty: off, and it says Send.
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        XCTAssertFalse(send.isEnabled, "\(look): an empty send at a shell prompt is off")
        XCTAssertEqual(send.label, "Send", "\(look): at a shell prompt the circle is Send")
        shoot(app, "\(look)-1-shell-empty")
        field.tap()
        field.typeText("claude")
        XCTAssertTrue(send.isEnabled, "\(look): a draft turns Send on")
        XCTAssertEqual(send.label, "Send")
        shoot(app, "\(look)-2-shell-draft")
        send.tap()
        // The agent takes the alternate screen; the draft is gone: the circle becomes Return.
        let returnOn = NSPredicate(format: "label == %@ AND isEnabled == true", "Return")
        let became = expectation(for: returnOn, evaluatedWith: send)
        wait(for: [became], timeout: 15)
        XCTAssertEqual(field.value as? String ?? "", "", "\(look): the draft went")
        shoot(app, "\(look)-3-agent-empty-return")
        // A draft over the agent is Send again.
        field.typeText("y")
        XCTAssertEqual(send.label, "Send", "\(look): a draft over a full-screen app is Send")
        shoot(app, "\(look)-4-agent-draft")
        send.tap()
        let backToReturn = expectation(for: returnOn, evaluatedWith: send)
        wait(for: [backToReturn], timeout: 10)
        // The empty Return goes (the mock agent ignores it and stays up).
        send.tap()
        XCTAssertEqual(send.label, "Return", "\(look): the agent is still up after a bare Return")
        // Escape leaves the agent: back at the shell, empty is off again. Escape sits past the
        // first keys of the scrolling key row.
        let escape = app.buttons["terminal.key.escape"].firstMatch
        if !(escape.exists && escape.isHittable) { app.buttons["terminal.key.control"].firstMatch.swipeLeft() }
        XCTAssertTrue(escape.waitForExistence(timeout: 5), "\(look): the key row's Escape")
        escape.tap()
        let offAgain = expectation(for: NSPredicate(format: "label == %@ AND isEnabled == false", "Send"), evaluatedWith: send)
        wait(for: [offAgain], timeout: 15)
        shoot(app, "\(look)-5-shell-again")
    }

    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
