import XCTest

/// T18 (Aziz, 2026-12-04, with a recording of the agent chat's send arrow popping in and out): "make
/// the appearance of the send button and disappearance of it have a nice but subtle transition just
/// like the ChatGPT app does". Every composer whose send button comes and goes with the draft
/// (`ComposerSendMotion`): the agent chat's, voice mode's button cross-fading with it, Chief's and New
/// Message's; and the terminal's, whose send stays and turns on and off.
///
/// Each case runs light and dark, slowly enough that a `video` run shows every transition on its
/// own: the first letter brings send, deleting to empty takes it away, a word typed and deleted
/// letter by letter. A fast type-and-send taps the arrow the moment it starts to appear, and the
/// message goes. Run with the step's `reducemotion=1` it is the Reduce Motion proof (a fade only;
/// SUMMARY.md quotes the simulator's setting).
final class ComposerSendTransitionUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// The agent chat as in Aziz's recording: a new chat no one sent a message in, keyboard up.
    @MainActor func testAgentChatSendComesAndGoesWithTheDraft() {
        for look in ["light", "dark"] {
            let app = launch(look, demo: "start-on-send")
            let field = app.textViews["chat.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the new chat's composer\n\(app.debugDescription)")
            focus(field)
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
            pause(1.2)
            let send = app.buttons["Send"].firstMatch
            XCTAssertFalse(send.exists, "\(look): an empty composer shows no send arrow")
            attach(app, "\(look)-chat-empty")

            mark("\(look) chat: first letter")
            field.typeText("h")
            XCTAssertTrue(send.waitForExistence(timeout: 2), "\(look): the first letter brings the send arrow\n\(app.debugDescription)")
            XCTAssertTrue(send.isEnabled, "\(look): the arrow sends")
            pause(1.2)
            attach(app, "\(look)-chat-typed")

            mark("\(look) chat: delete to empty")
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(send.waitForNonExistence(timeout: 2), "\(look): an emptied draft takes the arrow away\n\(app.debugDescription)")
            pause(1.2)

            // Once more, a letter at a time: the arrow comes once and stays while the draft grows,
            // and goes once, with the last letter.
            mark("\(look) chat: a word typed and deleted")
            for letter in ["h", "e", "y"] {
                field.typeText(letter)
                pause(0.35)
                XCTAssertTrue(send.exists, "\(look): the arrow stays while the draft grows")
            }
            pause(0.8)
            for left in [2, 1, 0] {
                field.typeText(XCUIKeyboardKey.delete.rawValue)
                pause(0.35)
                if left > 0 { XCTAssertTrue(send.exists, "\(look): the arrow stays while the draft has a letter") }
            }
            XCTAssertTrue(send.waitForNonExistence(timeout: 2), "\(look): the arrow goes with the last letter")
            pause(1.2)
            app.terminate()
        }
    }

    /// Typed and sent at once: one letter, then a tap where the arrow will be, sent without waiting
    /// for the arrow to settle (a coordinate tap, not an element tap that waits until it is
    /// hittable), so it lands while the arrow is still growing in. The message goes.
    @MainActor func testAgentChatFastTypeAndSendSends() {
        for look in ["light", "dark"] {
            let app = launch(look, demo: "start-on-send")
            let field = app.textViews["chat.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the new chat's composer\n\(app.debugDescription)")
            focus(field)
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
            pause(1.2)

            // Where the arrow sits: shown once, then taken away again.
            let send = app.buttons["Send"].firstMatch
            field.typeText("h")
            XCTAssertTrue(send.waitForExistence(timeout: 2), "\(look): the arrow comes\n\(app.debugDescription)")
            pause(0.8)
            let center = CGPoint(x: send.frame.midX, y: send.frame.midY)
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(send.waitForNonExistence(timeout: 2), "\(look): the arrow goes")
            pause(1.0)

            mark("\(look) chat: fast type and send")
            field.typeText("k")
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.x, dy: center.y)).tap()
            XCTAssertTrue(app.staticTexts["k"].waitForExistence(timeout: 10),
                          "\(look): the tap on the arrow as it grew in sent the message\n\(app.debugDescription)")
            pause(2)
            attach(app, "\(look)-chat-sent")
            app.terminate()
        }
    }

    /// Voice mode on (the DEV switch): with no draft the trailing circle is the voice button; the
    /// first letter cross-fades it into send in the same place, and deleting cross-fades it back.
    @MainActor func testAgentChatVoiceAndSendCrossFadeInPlace() {
        for look in ["light", "dark"] {
            let app = launch(look, demo: "voice-chat", voice: true)
            let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
            XCTAssertTrue(capsule.waitForExistence(timeout: 30), "\(look): the chat's composer\n\(app.debugDescription)")
            capsule.tap()
            let field = app.textViews["chat.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 10), "\(look): the composer opens\n\(app.debugDescription)")
            let voice = app.buttons["agentChat.composer.voice"].firstMatch
            XCTAssertTrue(voice.waitForExistence(timeout: 5), "\(look): an empty composer offers voice mode")
            pause(1.2)
            let voiceFrame = voice.frame
            attach(app, "\(look)-voice-empty")

            mark("\(look) voice: first letter")
            field.typeText("h")
            let send = app.buttons["Send"].firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 2), "\(look): the first letter brings send\n\(app.debugDescription)")
            XCTAssertTrue(voice.waitForNonExistence(timeout: 2), "\(look): send takes voice's place")
            XCTAssertEqual(send.frame.midX, voiceFrame.midX, accuracy: 1, "\(look): send sits where voice was")
            XCTAssertEqual(send.frame.midY, voiceFrame.midY, accuracy: 1, "\(look): send sits where voice was")
            pause(1.2)
            attach(app, "\(look)-voice-typed")

            mark("\(look) voice: delete to empty")
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(voice.waitForExistence(timeout: 2), "\(look): voice comes back with an empty draft")
            XCTAssertTrue(send.waitForNonExistence(timeout: 2), "\(look): send goes")
            pause(1.2)
            app.terminate()
        }
    }

    /// Chief's composer (Messages' bar, `ConversationComposerView`, also New Message's): send grows in
    /// over the microphone with the first letter and goes with the last, and a fast send goes.
    @MainActor func testChiefSendComesAndGoesWithTheDraft() {
        for look in ["light", "dark"] {
            let app = launch(look, demo: "chief-open")
            let field = app.textViews["conversation.composer.text"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): Chief's composer\n\(app.debugDescription)")
            focus(field)
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
            pause(1.2)
            let send = app.buttons["conversation.composer.send"].firstMatch
            XCTAssertFalse(shown(send), "\(look): an empty composer shows no send button")
            attach(app, "\(look)-chief-empty")

            mark("\(look) chief: first letter")
            field.typeText("h")
            XCTAssertTrue(wait(for: send, shown: true), "\(look): the first letter brings send\n\(app.debugDescription)")
            pause(1.2)
            attach(app, "\(look)-chief-typed")

            mark("\(look) chief: delete to empty")
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(wait(for: send, shown: false), "\(look): an emptied draft takes send away\n\(app.debugDescription)")
            pause(1.2)

            mark("\(look) chief: fast type and send")
            field.typeText("Show my agents table")
            send.tap()
            let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "a42")).firstMatch
            XCTAssertTrue(reply.waitForExistence(timeout: 15), "\(look): the fast send went (Chief answered)\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "\(look)-chief-sent")
            app.terminate()
        }
    }

    /// The Chief tab's New Message sheet uses Chief's composer (`ConversationComposerView`): the
    /// same motion before any conversation exists. The Chief root's own message box stays under
    /// the sheet, so the sheet's is the one on top.
    @MainActor func testNewMessageSendComesAndGoesWithTheDraft() {
        for look in ["light", "dark"] {
            let app = launch(look, demo: "new-message-mac-only")
            XCTAssertTrue(app.openNewMessageFromChief(), "\(look): New Message from the Chief tab's menu\n\(app.debugDescription)")
            let field = app.inNewMessage(.textView, "conversation.composer.text")
            XCTAssertTrue(field.waitForExistence(timeout: 10), "\(look): New Message's message bar\n\(app.debugDescription)")
            field.tap()
            pause(1.2)
            let send = app.inNewMessage(.button, "conversation.composer.send")
            XCTAssertFalse(shown(send), "\(look): an empty message shows no send button")

            mark("\(look) new message: first letter")
            field.typeText("h")
            XCTAssertTrue(wait(for: send, shown: true), "\(look): the first letter brings send\n\(app.debugDescription)")
            pause(1.2)
            attach(app, "\(look)-new-message-typed")

            mark("\(look) new message: delete to empty")
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(wait(for: send, shown: false), "\(look): an emptied message takes send away\n\(app.debugDescription)")
            pause(1.2)
            app.terminate()
        }
    }

    /// The terminal's send circle always shows (it rides the field's last line); a draft turns it on
    /// (accent fill) with the same motion, and an emptied draft turns it off.
    @MainActor func testTerminalSendTurnsOnAndOffWithTheDraft() {
        for look in ["light", "dark"] {
            let app = launch(look, demo: "ws-terminal-idle")
            let field = app.textViews["terminal.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the terminal composer\n\(app.debugDescription)")
            field.tap()
            pause(1.2)
            let send = app.buttons["terminal.composer.send"].firstMatch
            XCTAssertTrue(send.exists, "\(look): the send circle shows with no draft")
            XCTAssertFalse(send.isEnabled, "\(look): with no draft it is off")

            mark("\(look) terminal: first letter")
            field.typeText("l")
            XCTAssertTrue(waitEnabled(send, true), "\(look): the first letter turns send on")
            pause(1.2)
            attach(app, "\(look)-terminal-typed")

            mark("\(look) terminal: delete to empty")
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(waitEnabled(send, false), "\(look): an emptied draft turns send off")
            pause(1.2)
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor private func waitEnabled(_ element: XCUIElement, _ want: Bool, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.isEnabled == want { return true }
            pause(0.05)
        }
        return element.isEnabled == want
    }

    @MainActor private func launch(_ look: String, demo: String, voice: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if voice { app.launchEnvironment["CMUX_MOBILE_VOICE_MODE_DEMO"] = "1" }
        // The new chat of Aziz's recording ("What should Agent do?"): an agent tab no one sent a message
        // in, whose first message starts it on a scripted Mac (AgentChatStartOnSendUITests).
        if demo == "start-on-send" { app.launchEnvironment["CMUX_MOBILE_START_SCRIPT"] = "bound" }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-demo", demo,
                                "-devswitch.features.voice", voice ? "on" : "off"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// Taps until the field has the keyboard (a first tap can land while the chat still settles).
    @MainActor private func focus(_ field: XCUIElement) {
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
    }

    /// A UIKit button at opacity 0 may still be in the tree: shown means there and hittable.
    @MainActor private func shown(_ element: XCUIElement) -> Bool {
        element.exists && element.isHittable
    }

    @MainActor private func wait(for element: XCUIElement, shown want: Bool, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if shown(element) == want { return true }
            pause(0.05)
        }
        return shown(element) == want
    }

    /// A line in the step's console with the wall clock, to find each transition in the video.
    private func mark(_ step: String) {
        print("T18-MARK \(String(format: "%.3f", Date().timeIntervalSince1970)) \(step)")
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
