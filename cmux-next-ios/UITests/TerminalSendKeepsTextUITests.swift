import XCTest

/// Aziz, 2026-12-15, on the terminal composer: "tapping send loads the spinner and clears the text
/// content while it sends but keeps the attachments shown. it should keep the text as well while
/// it's being sent".
///
/// A draft with two photos and a file whose uploads take 4 s each, the keyboard up: while the send
/// button spins, the field still holds the draft, takes no typed keys, keeps its height, and the
/// keyboard stays up. Sent, the text and the attachments go together.
final class TerminalSendKeepsTextUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testTextStaysWhileAttachmentsSend() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_COMPOSER"] = "sending"
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPLOAD_SECONDS"] = "4"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-composer"]
        app.launch()
        defer { app.terminate() }

        let field = app.textViews["terminal.composer.field"]
        let send = app.buttons["terminal.composer.send"]
        let attachment = app.descendants(matching: .any)["terminal.attachment"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the composer field\n\(app.debugDescription)")
        XCTAssertTrue(send.waitForExistence(timeout: 10), "the send button")
        XCTAssertTrue(attachment.waitForExistence(timeout: 10), "the demo's attachments")
        let draft = "Here is the log"
        XCTAssertTrue(Self.text(field).contains(draft), "the demo's draft: \(Self.text(field))")

        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard comes up")
        Thread.sleep(forTimeInterval: 1)
        let before = field.frame
        shoot(app, "1-ready")

        send.tap()
        var sawSending = false
        var frames: [String] = []
        for index in 1...8 {
            // The field and the attachments first, the label last: a label still "Sending" after
            // them means they were read while it sent (the upload can end between two reads).
            let value = Self.text(field), frame = field.frame, attached = attachment.exists
            let label = send.label
            frames.append("\(index) \(label) \(frame) \(value.debugDescription)")
            guard label == "Sending" else { break }
            sawSending = true
            XCTAssertTrue(value.contains(draft), "frame \(index): the text stays while it sends: \(value.debugDescription)")
            XCTAssertTrue(attached, "frame \(index): the attachments stay while they send")
            XCTAssertEqual(frame.height, before.height, accuracy: 0.5, "frame \(index): the field keeps its height")
            XCTAssertEqual(frame.minY, before.minY, accuracy: 0.5, "frame \(index): the field stays in place")
            XCTAssertTrue(app.keyboards.firstMatch.exists, "frame \(index): the keyboard stays up")
            shoot(app, "2-sending-\(index)")
            if index == 2 {
                // A key typed while it sends neither joins the text on its way nor is lost in it.
                field.typeText("x")
                let after = Self.text(field)
                if send.label == "Sending" {
                    XCTAssertEqual(after, value, "the field takes no edits while it sends")
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        let list = XCTAttachment(string: frames.joined(separator: "\n"))
        list.name = "sending-frames"
        list.lifetime = .keepAlways
        add(list)
        XCTAssertTrue(sawSending, "the button showed its sending state: \(frames)")

        XCTAssertTrue(attachment.waitForNonExistence(timeout: 20), "the attachments went with the send")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertFalse(Self.text(field).contains(draft), "sent: the text went with them: \(Self.text(field))")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "sent: the keyboard stays up")
        shoot(app, "3-sent")
    }

    private static func text(_ field: XCUIElement) -> String {
        (field.value as? String) ?? ""
    }

    @MainActor
    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
