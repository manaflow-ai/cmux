import XCTest

/// Voice mode is hidden for v1 (Aziz, 2026-12-04, I56: "hide voice mode from the iOS app, including
/// the audio button to the right of the agent GUI composer"). One DEV switch, `features.voice`, that
/// Release ignores (UnfinishedFeature.voice). Mock data, light and dark.
///
/// - Hidden (the switch off, as Release always is): the agent chat composer has no voice button,
///   collapsed or open, and an empty one shows no send arrow either; typing brings the send arrow.
///   The terminal composer has no voice button while an agent runs there. Chief's composer has no
///   record (audio message) button.
/// - Switch on: both voice buttons are back (VoiceModeUITests walks voice mode itself).
final class VoiceHiddenUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testAgentChatComposerHasNoVoiceButtonLightAndDark() {
        for look in ["light", "dark"] {
            let app = launch(look, on: false, demo: "voice-chat")
            let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
            XCTAssertTrue(capsule.waitForExistence(timeout: 30), "\(look): the chat's composer\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "hidden-\(look)-chat-collapsed")
            XCTAssertFalse(app.buttons["agentChat.composer.voice"].exists, "\(look): the collapsed composer has no voice button")
            XCTAssertFalse(app.buttons["Send"].exists, "\(look): the collapsed composer has no send arrow")

            capsule.tap()
            let field = app.textViews["chat.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 5), "\(look): the composer opens\n\(app.debugDescription)")
            pause(1)
            attach(app, "hidden-\(look)-chat-open-empty")
            XCTAssertFalse(app.buttons["agentChat.composer.voice"].exists, "\(look): the open composer has no voice button")
            XCTAssertFalse(app.buttons["Send"].exists, "\(look): an empty composer shows no send arrow")

            field.typeText("her")
            let send = app.buttons["Send"].firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 5), "\(look): a draft brings the send arrow\n\(app.debugDescription)")
            XCTAssertTrue(send.isEnabled, "\(look): the send arrow sends")
            pause(0.8)
            attach(app, "hidden-\(look)-chat-typed")
            XCTAssertFalse(app.buttons["agentChat.composer.voice"].exists, "\(look): no voice button beside the send arrow")
            app.terminate()
        }
    }

    @MainActor func testTerminalComposerHasNoVoiceButtonLightAndDark() {
        for look in ["light", "dark"] {
            let app = launch(look, on: false, demo: "voice-terminal")
            let send = app.buttons["terminal.composer.send"].firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 30), "\(look): the terminal composer\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "hidden-\(look)-terminal")
            XCTAssertFalse(app.buttons["terminal.composer.voice"].exists, "\(look): the terminal composer has no voice button")
            app.terminate()
        }
    }

    /// Chief's composer (Messages' bar) records audio messages with its microphone button: hidden too,
    /// empty or typed, so nothing in Chief asks for the microphone.
    @MainActor func testChiefComposerHasNoRecordButtonLightAndDark() {
        for look in ["light", "dark"] {
            let app = launch(look, on: false, demo: "chief-open")
            let field = app.textViews.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): Chief's composer\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "hidden-\(look)-chief-empty")
            XCTAssertFalse(app.buttons["conversation.composer.record"].exists, "\(look): Chief's composer has no record button")
            app.terminate()
        }
    }

    @MainActor func testSwitchOnShowsBothVoiceButtons() {
        let chat = launch("dark", on: true, demo: "voice-chat")
        XCTAssertTrue(chat.buttons["agentChat.composer.voice"].waitForExistence(timeout: 30),
                      "with the switch on the chat composer has its voice button\n\(chat.debugDescription)")
        pause(1)
        attach(chat, "on-dark-chat-collapsed")
        chat.terminate()

        let terminal = launch("dark", on: true, demo: "voice-terminal")
        XCTAssertTrue(terminal.buttons["terminal.composer.voice"].waitForExistence(timeout: 30),
                      "with the switch on the terminal composer has its voice button\n\(terminal.debugDescription)")
        pause(1)
        attach(terminal, "on-dark-terminal")
        terminal.terminate()

        let chief = launch("dark", on: true, demo: "chief-open")
        XCTAssertTrue(chief.buttons["conversation.composer.record"].waitForExistence(timeout: 30),
                      "with the switch on Chief's composer has its record button\n\(chief.debugDescription)")
        pause(1)
        attach(chief, "on-dark-chief")
        chief.terminate()
    }

    // MARK: Helpers

    /// Every launch names the switch: a launch argument is stored in the app's defaults.
    @MainActor private func launch(_ look: String, on: Bool, demo: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_VOICE_MODE_DEMO"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-demo", demo,
                                "-devswitch.features.voice", on ? "on" : "off"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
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
