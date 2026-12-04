import XCTest

/// The agent chat composer against Aziz's ChatGPT references (2026-12-03, an iPhone 17 Pro Max):
/// the `+` button, the capsule's width and height, and the send arrow. Shoots the composer in
/// the references' three states, in dark and light: at rest (no draft, keyboard down), typing
/// (keyboard up, a draft) and typed (a draft, keyboard down), with the controls' frames.
final class ChatComposerParityUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testComposerDark() throws {
        try walk(look: "dark", appearance: .dark)
    }

    @MainActor
    func testComposerLight() throws {
        try walk(look: "light", appearance: .light)
    }

    @MainActor
    private func walk(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-chat"]
        app.launch()
        defer { app.terminate() }

        // At rest: a chat with turns, no draft, the keyboard down (the one-line capsule).
        let capsule = app.buttons["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(capsule.waitForExistence(timeout: 30), "\(look): the composer at rest\n\(app.debugDescription)")
        settle()
        record(app, look: look, state: "rest")

        // Typing: the keyboard up and a draft.
        capsule.tap()
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(look): the field\n\(app.debugDescription)")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        field.typeText("her")
        settle()
        record(app, look: look, state: "typing-keyboard")

        // Typed: the draft stays, the keyboard goes down (a tap on the page).
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10), "\(look): the keyboard goes down")
        settle()
        record(app, look: look, state: "typed")
    }

    @MainActor
    private func settle() {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the composer settles")], timeout: 1.5)
    }

    /// A screenshot of `state` and the composer's control frames (points).
    @MainActor
    private func record(_ app: XCUIApplication, look: String, state: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "\(look)-\(state)"
        shot.lifetime = .keepAlways
        add(shot)
        var lines = ["window \(app.windows.firstMatch.frame)"]
        let controls: [(String, XCUIElement)] = [
            ("add", app.buttons["Add"].firstMatch),
            ("send", app.buttons["Send"].firstMatch),
            ("field", app.textViews["chat.composer.field"].firstMatch),
            ("capsule", app.buttons["agentChat.composer.collapsed"].firstMatch),
        ]
        for (name, element) in controls where element.exists {
            lines.append("\(name) \(element.frame)")
        }
        let frames = XCTAttachment(string: lines.joined(separator: "\n"))
        frames.name = "\(look)-\(state)-frames"
        frames.lifetime = .keepAlways
        add(frames)
    }
}
