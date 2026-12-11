import XCTest

/// User report 2026-11-12 (iPhone): a multi-line draft in the terminal's
/// "Message" composer ran below the rounded field, caret line outside it, and
/// "it go down when i y". Every composer grows upward from a fixed bottom edge
/// a line at a time, then keeps its height and scrolls inside. Screenshots at
/// one, three, six and nine lines in the terminal composer and the agent
/// chat's composer (before/after evidence for the fix).
final class ComposerGrowUpUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    private static let line = "this is a longer message for the agent"

    @MainActor
    func testTerminalComposerGrowsUpAndScrolls() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 20), "composer field\n\(app.debugDescription)")
        field.tap()
        try grow(app, field, "terminal")
    }

    @MainActor
    func testChatComposerGrowsUpAndScrolls() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-chat"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "chat composer field\n\(app.debugDescription)")
        if !app.keyboards.firstMatch.exists { field.tap() }
        try grow(app, field, "chat")
    }

    /// Types nine lines; the field's bottom edge stays put while it grows, and
    /// past its maximum the height stops changing.
    @MainActor
    private func grow(_ app: XCUIApplication, _ field: XCUIElement, _ name: String) throws {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up")
        field.typeText("one")
        let oneLine = field.frame
        if name == "terminal" {
            // The text view runs the field's whole height (user report
            // 2026-11-13: a scrolled draft was cut 6 pt inside the glass):
            // one line is the field's 40 pt.
            XCTAssertEqual(oneLine.height, 40, accuracy: 1, "terminal: the text view is the field's full height")
        }
        // The send circle rides the last line: its distance from the field's
        // bottom never changes as the field grows. (Its accessibility frame is
        // not the drawn circle, so the distance is compared, not a fixed 6 pt.)
        let sendGap = name == "terminal" ? oneLine.maxY - app.buttons["terminal.composer.send"].firstMatch.frame.maxY : 0
        attach(app, "\(name)-1-line")
        var frames: [Int: CGRect] = [1: oneLine]
        for count in 2...9 {
            field.typeText("\n\(Self.line)")
            frames[count] = field.frame
            if name == "terminal" {
                let send = app.buttons["terminal.composer.send"].firstMatch.frame
                XCTAssertEqual(field.frame.maxY - send.maxY, sendGap, accuracy: 1, "terminal: the send circle keeps its place on the last line at \(count) lines")
            }
            if [3, 6, 9].contains(count) { attach(app, "\(name)-\(count)-lines") }
        }
        // A keystroke on the last line, as in the report ("when i y").
        field.typeText("y")
        let afterKey = field.frame
        attach(app, "\(name)-9-lines-plus-y")
        // Scroll the draft by hand, as in the 2026-11-16 report: UIKit shows
        // its scroll bar while a drag scrolls, so this frame is where a bar
        // along the field's right edge would show.
        field.swipeDown(velocity: .slow)
        attach(app, "\(name)-9-lines-dragged")
        for (count, frame) in frames.sorted(by: { $0.key < $1.key }) {
            print("composer-grow \(name) lines=\(count) frame=\(frame)")
            XCTAssertEqual(frame.maxY, oneLine.maxY, accuracy: 1, "\(name): the bottom edge stays put at \(count) lines")
        }
        // Each typed line after the first wraps to two, so eight entries are 15
        // lines: past both maximums (the chat's six, the terminal's 14).
        let nine = try XCTUnwrap(frames[9]), eight = try XCTUnwrap(frames[8]), three = try XCTUnwrap(frames[3])
        XCTAssertGreaterThan(three.height, oneLine.height, "\(name): grows with its lines")
        XCTAssertEqual(nine.height, eight.height, accuracy: 1, "\(name): stops growing at its maximum and scrolls")
        XCTAssertEqual(afterKey.minY, nine.minY, accuracy: 0.5, "\(name): a key on the same line moves nothing")
        XCTAssertEqual(afterKey.height, nine.height, accuracy: 0.5, "\(name): a key on the same line keeps the height")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
