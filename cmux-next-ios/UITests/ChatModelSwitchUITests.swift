import XCTest

/// Switching models in a started chat, as on the Mac: a pick of another agent's model shows on the
/// model button, nothing moves until Send, and the message goes on in the same tab on that model.
/// A refusal keeps the message, the pick and the chat.
final class ChatModelSwitchUITests: XCTestCase {
    static let refusal = "Codex isn't signed in."

    override func setUp() { continueAfterFailure = false }

    @MainActor func testNextMessageGoesOnInTheSameTabLight() throws { try switchModel(dark: false) }
    @MainActor func testNextMessageGoesOnInTheSameTabDark() throws { try switchModel(dark: true) }

    @MainActor
    private func switchModel(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launch(look)
        defer { app.terminate() }
        let tabs = chips(app)
        let own = modelName(app)
        pickLuna(app, look)
        XCTAssertTrue(waitFor(5) { self.modelName(app) == "GPT-6 Luna" }, "the pick shows: \(modelName(app))")
        XCTAssertTrue((picker(app).value as? String)?.contains("Your next message switches this chat to Codex") ?? false,
                      "and says what Send does: \(String(describing: picker(app).value))")
        XCTAssertEqual(chips(app), tabs, "the pick opened no tab")
        attach(app, "switch-\(look)-2-held")

        // The chat's own model again drops the pick; the same pick again holds it.
        picker(app).tap()
        pause(0.8)
        attach(app, "switch-\(look)-3-held-menu")
        row(app, "Claude Code").tap()
        let back = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != 'agentChat.composer.model'", own)).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "the chat's own model\n\(app.debugDescription)")
        back.tap()
        XCTAssertTrue(waitFor(5) { self.modelName(app) == own }, "back on \(own): \(modelName(app))")
        pickLuna(app, nil)

        send("Carry on from here", in: app)
        XCTAssertTrue(app.staticTexts["Carry on from here"].waitForExistence(timeout: 10), "the message is in the chat\n\(app.debugDescription)")
        XCTAssertEqual(chips(app), tabs, "in the same tab")
        openComposer(app)
        XCTAssertTrue(waitFor(10) { self.modelName(app) == "GPT-6 Luna" && !((self.picker(app).value as? String)?.contains("next message") ?? true) },
                      "the chat runs the model now: \(String(describing: picker(app).value))")
        attach(app, "switch-\(look)-4-switched")
    }

    @MainActor func testARefusalKeepsTheMessageAndThePick() throws {
        let app = launch("light", environment: ["CMUX_MOBILE_MOCK_FORK_FAIL": Self.refusal])
        // The chat keeps its draft for the next launch: the next test would type after it.
        defer {
            onScreen(app, app.textViews.matching(identifier: "chat.composer.field"))
                .typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Carry on from here".count))
            pause(1)
            app.terminate()
        }
        pickLuna(app, nil)
        send("Carry on from here", in: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", Self.refusal)).firstMatch
            .waitForExistence(timeout: 10), "the Mac's words\n\(app.debugDescription)")
        attach(app, "switch-refused")
        XCTAssertEqual(app.textViews["chat.composer.field"].firstMatch.value as? String, "Carry on from here", "the message stays")
        XCTAssertEqual(modelName(app), "GPT-6 Luna", "and the pick")
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ look: String, environment: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_MAC_CATALOG"] = MacCatalogFixture.json
        app.launchEnvironment.merge(environment) { _, new in new }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-tab",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launch()
        XCTAssertTrue(waitFor(30) { !self.chips(app).isEmpty }, "the workspace's tabs\n\(app.debugDescription)")
        pause(1.5)
        openComposer(app)
        XCTAssertTrue(waitFor(15) { self.picker(app).exists && self.picker(app).isEnabled }, "the picker\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func pickLuna(_ app: XCUIApplication, _ look: String?) {
        picker(app).tap()
        let codex = row(app, "Codex")
        XCTAssertTrue(codex.waitForExistence(timeout: 5), "Codex is listed\n\(app.debugDescription)")
        if let look { pause(0.6); attach(app, "switch-\(look)-1-menu") }
        codex.tap()
        let luna = app.buttons.matching(NSPredicate(format: "label == 'GPT-6 Luna' AND identifier != 'agentChat.composer.model'")).firstMatch
        XCTAssertTrue(luna.waitForExistence(timeout: 5), "Codex's models\n\(app.debugDescription)")
        luna.tap()
        pause(0.6)
    }

    /// The model button on the screen (the tab's neighbours keep their pages, off it).
    @MainActor
    private func picker(_ app: XCUIApplication) -> XCUIElement { onScreen(app, app.buttons.matching(identifier: "agentChat.composer.model")) }

    @MainActor
    private func modelName(_ app: XCUIApplication) -> String {
        (picker(app).value as? String)?.components(separatedBy: ", ").first ?? ""
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "(label == %@ OR label BEGINSWITH %@) AND identifier != 'agentChat.composer.model'", name, "\(name),")).firstMatch
    }

    @MainActor
    private func onScreen(_ app: XCUIApplication, _ query: XCUIElementQuery) -> XCUIElement {
        let screen = app.frame
        return query.allElementsBoundByIndex.first { !$0.frame.isEmpty && screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) } ?? query.firstMatch
    }

    @MainActor
    private func openComposer(_ app: XCUIApplication) {
        let fields = app.textViews.matching(identifier: "chat.composer.field")
        if waitFor(3, { self.onScreen(app, fields).exists }) { return }
        let collapsed = app.buttons.matching(identifier: "agentChat.composer.collapsed")
        if waitFor(5, { self.onScreen(app, collapsed).exists }) { onScreen(app, collapsed).tap() }
        XCTAssertTrue(waitFor(10) { self.onScreen(app, fields).exists }, "the composer\n\(app.debugDescription)")
    }

    @MainActor
    private func send(_ message: String, in app: XCUIApplication) {
        let field = onScreen(app, app.textViews.matching(identifier: "chat.composer.field"))
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            pause(1)
        }
        field.typeText(message)
        onScreen(app, app.buttons.matching(identifier: "agentChat.composer.send")).tap()
    }

    @MainActor
    private func chips(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.map(\.identifier)
    }

    @MainActor
    private func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            pause(0.25)
        }
        return condition()
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
