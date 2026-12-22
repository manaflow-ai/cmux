import XCTest

/// Aziz, 2026-12-21: "cmd + backspace on ios doesnt work" (a hardware keyboard on iPhone or iPad).
///
/// Each test types a draft into one of the app's text fields with the hardware keyboard, then sends
/// Command-Delete (delete to the start of the line, the system's behaviour in every text view) and
/// Option-Delete (delete the word before the caret), and reads the field back.
final class HardwareDeleteKeysUITests: XCTestCase {
    static let draft = "hello there world"

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    /// Chief's composer (`ConversationComposerView`).
    @MainActor
    func testChiefComposer() throws {
        let app = launch(["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open"])
        defer { app.terminate() }
        check(app, field: app.textViews["conversation.composer.text"], "Chief composer")
    }

    /// The agent chat's composer (`ChatComposerField`).
    @MainActor
    func testAgentChatComposer() throws {
        let app = launch(["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-chat"])
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        check(app, field: field, "agent chat composer")
    }

    /// The terminal's composer bar (`ComposerTextView`).
    @MainActor
    func testTerminalComposer() throws {
        let app = launch(["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"])
        defer { app.terminate() }
        check(app, field: app.textViews["terminal.composer.field"], "terminal composer")
    }

    /// The command palette's search field (a SwiftUI `TextField`).
    @MainActor
    func testPaletteField() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top"]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["tabs.strip"].firstMatch.waitForExistence(timeout: 15), "strip")
        pause(1.0)
        app.typeKey("p", modifierFlags: [.command, .shift])
        let own = app.textFields["palette.field"].firstMatch
        let field = own.waitForExistence(timeout: 5) ? own : app.searchFields.firstMatch
        check(app, field: field, "palette field")
    }

    /// Control: the system's Settings app search field, which none of our code touches.
    @MainActor
    func testProbeSystemSettingsSearch() throws {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        defer { settings.terminate() }
        let field = settings.searchFields.firstMatch
        if !field.waitForExistence(timeout: 10) { settings.swipeDown() }
        check(settings, field: field, "Settings search (control)")
    }

    /// Probe: an unmodified hardware Delete through typeKey reaches the terminal composer.
    @MainActor
    func testProbePlainHardwareDelete() throws {
        let app = launch(["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"])
        defer { app.terminate() }
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        field.tap()
        pause(0.8)
        field.typeText("abc")
        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])
        pause(0.5)
        XCTAssertEqual(text(field), "ab", "plain hardware Delete")
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: .command)
        pause(0.5)
        field.typeText("X")
        XCTAssertEqual(text(field), "Xab", "Command-Left moves to the line's start")
    }

    // MARK: Flow

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += arguments
        app.launch()
        return app
    }

    /// Types the draft, Command-Delete must empty the line; types it again, Option-Delete must take
    /// the last word only.
    @MainActor
    private func check(_ app: XCUIApplication, field: XCUIElement, _ name: String) {
        guard field.waitForExistence(timeout: 30) else {
            return XCTFail("\(name): no field\n\(app.debugDescription)")
        }
        field.tap()
        pause(0.8)
        field.typeText(Self.draft)
        pause(0.4)
        XCTAssertEqual(text(field), Self.draft, "\(name): the draft was typed")
        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: .command)
        pause(0.6)
        keep(app, "\(name)~~after-command-delete")
        XCTAssertEqual(text(field), "", "\(name): Command-Delete deletes to the start of the line")

        clear(field)
        field.typeText(Self.draft)
        pause(0.4)
        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: .alternate)
        pause(0.6)
        keep(app, "\(name)~~after-option-delete")
        XCTAssertEqual(text(field), "hello there ", "\(name): Option-Delete deletes the word before the caret")
    }

    /// The field's text, without its placeholder.
    private func text(_ field: XCUIElement) -> String {
        let value = field.value as? String ?? ""
        return value == field.placeholderValue ? "" : value
    }

    private func clear(_ field: XCUIElement) {
        let count = text(field).count
        if count > 0 { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count)) }
        pause(0.3)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func keep(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
