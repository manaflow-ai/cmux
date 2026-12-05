import XCTest

/// Redundant-UI chat-07: the agent chat composer's + menu. The mode is picked in the model pill's
/// Mode submenu, so + has no second "Permission Mode" copy (the Plan Mode toggle stays, as on the
/// Mac). "Commands" is one row: it types "/" into the field and the composer's own suggestions
/// list every command, filtered as the name is typed, instead of a system menu of all of them.
/// Dark and light; with no draft and with one (the draft stays after the "/").
final class ChatPlusMenuDedupeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testPlusMenuDark() throws { try walk(look: "dark", appearance: .dark) }

    @MainActor
    func testPlusMenuLight() throws { try walk(look: "light", appearance: .light) }

    @MainActor
    private func walk(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "voice-chat"]
        app.launch()
        defer { app.terminate() }
        let capsule = app.buttons["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(capsule.waitForExistence(timeout: 30), "\(look): the composer\n\(app.debugDescription)")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the chat settles")], timeout: 1.5)

        // No draft: the menu's rows, then Commands.
        try openPlus(app, look: look, state: "empty")
        app.buttons["Commands"].firstMatch.tap()
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(look): the field opens\n\(app.debugDescription)")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up to type the name")
        XCTAssertEqual(field.value as? String, "/", "\(look): Commands types a slash")
        try expectSuggestions(app, look: look, state: "empty", names: ["/review", "/compact", "/init", "/test"])
        // The list filters as the name is typed.
        field.typeText("re")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the list filters")], timeout: 0.8)
        XCTAssertTrue(app.staticTexts["/review"].exists, "\(look): /re keeps /review")
        XCTAssertFalse(app.staticTexts["/compact"].exists, "\(look): /re drops /compact")
        attach(app, "\(look)-empty-filtered")

        // A draft: Commands puts the slash before it and keeps it.
        field.clearAndType("fix the build")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10), "\(look): the keyboard goes down")
        try openPlus(app, look: look, state: "draft")
        app.buttons["Commands"].firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        XCTAssertEqual(field.value as? String, "/fix the build", "\(look): the draft stays after the slash")
        attach(app, "\(look)-draft-after-commands")
    }

    /// Opens + and checks its rows: Plan Mode and one Commands row, no Permission Mode.
    @MainActor
    private func openPlus(_ app: XCUIApplication, look: String, state: String) throws {
        let plus = app.buttons["Add"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 10), "\(look) \(state): the + button")
        plus.tap()
        let commands = app.buttons["Commands"].firstMatch
        XCTAssertTrue(commands.waitForExistence(timeout: 5), "\(look) \(state): + has Commands\n\(app.debugDescription)")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the menu settles")], timeout: 0.8)
        let rows = try Self.labels(app.snapshot())
        let note = XCTAttachment(string: "\(look) \(state) + menu: \(rows)")
        note.name = "\(look)-\(state)-plus-rows"
        note.lifetime = .keepAlways
        add(note)
        attach(app, "\(look)-\(state)-plus")
        for kept in ["Photos", "Files", "Mention a File", "Plan Mode", "Commands"] {
            XCTAssertTrue(rows.contains(kept), "\(look) \(state): + keeps \(kept): \(rows)")
        }
        XCTAssertFalse(rows.contains("Permission Mode"), "\(look) \(state): no second mode picker in +: \(rows)")
        // Commands is a row, not a submenu listing every command.
        XCTAssertFalse(rows.contains("/review"), "\(look) \(state): + lists no commands itself: \(rows)")
    }

    @MainActor
    private func expectSuggestions(_ app: XCUIApplication, look: String, state: String, names: [String]) throws {
        let first = app.staticTexts[names[0]]
        XCTAssertTrue(first.waitForExistence(timeout: 5), "\(look) \(state): the slash suggestions show\n\(app.debugDescription)")
        for name in names {
            XCTAssertTrue(app.staticTexts[name].exists, "\(look) \(state): suggestions list \(name)")
        }
        attach(app, "\(look)-\(state)-suggestions")
    }

    /// Every button's and menu item's label in `snapshot`, in tree order.
    private static func labels(_ snapshot: XCUIElementSnapshot) -> [String] {
        let own = [.button, .menuItem, .switch, .toggle].contains(snapshot.elementType) ? [snapshot.label] : []
        return own + snapshot.children.flatMap { labels($0) }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private extension XCUIElement {
    /// Replaces the field's text: selects it all and types over it.
    func clearAndType(_ text: String) {
        let current = (value as? String) ?? ""
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
    }
}
