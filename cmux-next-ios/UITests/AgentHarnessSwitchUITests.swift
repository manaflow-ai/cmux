import XCTest

/// Aziz, 2026-12-05: "Can't pick a different harness/model family and can't fork chats?"
///
/// The Mac's composer picker lists every harness of its catalog with its models
/// (`ComposerPickers.tsx`); the phone's listed the chat's own harness only, and Fork Conversation…
/// was only in the tab's menu. Here the Mac is a real one's catalog (``MacCatalogFixture``). T45
/// (Aziz: "Everything should be allowed by default."): every harness it lists is offered, Cursor
/// and Antigravity too, and the Mac answers the start.
///
/// - An empty tab: the picker lists the other harnesses; a pick of Codex's GPT-6 Luna makes Codex
///   the chat's agent, and the first message starts Codex on it.
/// - A started chat: a pick of Codex's GPT-6 Luna opens a new Codex chat on it beside the chat, as
///   the Mac's `chat.new {harness}`; the chat itself stays as it was.
/// - Fork Conversation… from the picker's menu: the tab's question of where the copy opens; In a New
///   Tab opens the copy. A refusal shows the Mac's words.
/// - Fork Conversation… sits above the other agents, so it shows without a scroll in the menu a raised
///   keyboard leaves on an iPhone 16e with three other agents listed (below them, it was under the fold).
///
/// Each state is a screenshot, and the run's video shows them in order.
final class AgentHarnessSwitchUITests: XCTestCase {
    static let forkRefusal = "This chat was started on the Mac, so acpmux can't copy it from here yet."

    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: Tests

    @MainActor func testEmptyTabSwitchesHarnessLight() throws { try emptyTab(dark: false) }
    @MainActor func testEmptyTabSwitchesHarnessDark() throws { try emptyTab(dark: true) }
    @MainActor func testStartedChatOpensNewChatOnHarnessLight() throws { try startedChat(dark: false) }
    @MainActor func testStartedChatOpensNewChatOnHarnessDark() throws { try startedChat(dark: true) }
    @MainActor func testForkFromComposerLight() throws { try fork(dark: false, refused: false) }
    @MainActor func testForkFromComposerDark() throws { try fork(dark: true, refused: false) }
    @MainActor func testForkRefusedShowsTheMacsWordsLight() throws { try fork(dark: false, refused: true) }
    @MainActor func testForkRefusedShowsTheMacsWordsDark() throws { try fork(dark: true, refused: true) }
    @MainActor func testForkShowsWithoutScrollingLight() throws { try forkInView(dark: false) }
    @MainActor func testForkShowsWithoutScrollingDark() throws { try forkInView(dark: true) }
    @MainActor func testEachAgentOnceByItsNameLight() throws { try eachAgentOnce(dark: false) }
    @MainActor func testEachAgentOnceByItsNameDark() throws { try eachAgentOnce(dark: true) }

    // MARK: An empty tab

    @MainActor
    private func emptyTab(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_START_SCRIPT"] = "bound"
        app.launchEnvironment["CMUX_MOBILE_START_PAUSE"] = "2"
        app.launchEnvironment["CMUX_MOBILE_START_TAB"] = "t-claude"
        app.launchEnvironment["CMUX_MOBILE_DEMO_MAC_CATALOG"] = MacCatalogFixture.json
        app.launchEnvironment["CMUX_MOBILE_DEMO_CATALOG_DELAY"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "start-on-send",
                                "-cmuxMobile.settings.appearance", look]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        defer { app.terminate() }
        openComposer(app)
        let picker = onScreen(app, "agentChat.composer.model")
        XCTAssertTrue(waitFor(20) { (picker().value as? String).map { $0 != "Loading" && $0.hasPrefix("Opus 5.5") } ?? false },
                      "the Mac's start model shows: \(String(describing: picker().value))\n\(app.debugDescription)")
        attach(app, "empty-\(look)-1-claude")

        picker().tap()
        let codex = agentRow(app, "Codex")
        let listed = codex.waitForExistence(timeout: 5)
        pause(0.6)
        attach(app, "empty-\(look)-2-menu-other-agents")
        XCTAssertTrue(listed, "the picker lists Codex, another harness of the Mac\n\(app.debugDescription)")
        let cursor = agentRow(app, "Cursor")
        XCTAssertTrue(cursor.exists, "Cursor is listed too")
        XCTAssertTrue(cursor.isEnabled, "T45: a harness an older acpmux called not startable is offered")
        XCTAssertFalse(cursor.label.contains("Not available from here"), "no phone-side refusal: \(cursor.label)")
        XCTAssertTrue(agentRow(app, "Antigravity").exists, "Antigravity is listed")
        XCTAssertFalse(agentRow(app, "Claude").exists, "the chat's own harness is not listed twice")

        codex.tap()
        let luna = app.buttons["GPT-6 Luna"].firstMatch
        XCTAssertTrue(luna.waitForExistence(timeout: 5), "Codex's models\n\(app.debugDescription)")
        attach(app, "empty-\(look)-3-codex-models")
        luna.tap()
        XCTAssertTrue(waitFor(5) { (picker().value as? String)?.hasPrefix("GPT-6 Luna") ?? false },
                      "the picked model shows: \(String(describing: picker().value))")
        let field = app.textViews["chat.composer.field"]
        // The empty field's accessibility label is its placeholder (`ComposerReturnTextView`).
        XCTAssertTrue(waitFor(5) { field.label.contains("Ask Codex") }, "the field asks Codex: \(field.label)")
        attach(app, "empty-\(look)-4-codex-picked")

        // The menu now offers Claude Code as the other one.
        picker().tap()
        XCTAssertTrue(agentRow(app, "Claude").waitForExistence(timeout: 5), "Claude Code is listed now")
        XCTAssertFalse(agentRow(app, "Codex").exists, "Codex is the chat's own now")
        attach(app, "empty-\(look)-5-menu-after")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        pause(0.6)

        send("Fix the pricing page", in: app)
        XCTAssertTrue(app.staticTexts["Fix the pricing page"].waitForExistence(timeout: 5), "the message shows")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Starting'")).firstMatch
            .waitForNonExistence(timeout: 30), "the chat starts")
        openComposer(app)
        XCTAssertTrue(waitFor(15) { (picker().value as? String)?.hasPrefix("GPT-6 Luna, ") ?? false },
                      "the started chat runs Codex's GPT-6 Luna: \(String(describing: picker().value))")
        // The Mac binds the tab with the agent it started, so the header names Codex, not the tab's Claude.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Codex · cmux")).firstMatch
            .waitForExistence(timeout: 5), "the header names Codex\n\(app.debugDescription)")
        attach(app, "empty-\(look)-6-started-on-codex")
    }

    // MARK: A started chat

    @MainActor
    private func startedChat(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launchTab(look)
        defer { app.terminate() }
        let before = chips(app)
        XCTAssertEqual(activeChip(app), "t-claude", "the Claude chat is the page")
        attach(app, "started-\(look)-1-chat")

        openPicker(app)
        let codex = agentRow(app, "Codex")
        let listed = codex.waitForExistence(timeout: 5)
        pause(0.6)
        attach(app, "started-\(look)-2-menu")
        XCTAssertTrue(listed, "the picker lists Codex\n\(app.debugDescription)")
        XCTAssertEqual(codex.label, "Codex", "the agent's plain name; the section says a pick opens a new chat")
        XCTAssertTrue(app.staticTexts["New Chat With"].firstMatch.exists, "the section names where a pick goes")
        let cursor = agentRow(app, "Cursor")
        XCTAssertTrue(cursor.exists && cursor.isEnabled, "T45: Cursor is offered")
        XCTAssertFalse(cursor.label.contains("Not available from here"), "no phone-side refusal: \(cursor.label)")
        XCTAssertTrue(forkRow(app).exists, "Fork Conversation… is in the menu")

        codex.tap()
        let luna = app.buttons["GPT-6 Luna"].firstMatch
        XCTAssertTrue(luna.waitForExistence(timeout: 5), "Codex's models\n\(app.debugDescription)")
        attach(app, "started-\(look)-3-codex-models")
        luna.tap()

        // A new chat on Codex's GPT-6 Luna comes to the front; the Claude chat stays.
        XCTAssertTrue(waitFor(15) { self.activeChip(app).map { $0 != "t-claude" } ?? false },
                      "a new chat is the page: active \(activeChip(app) ?? "-")\n\(app.debugDescription)")
        let picker = onScreen(app, "agentChat.composer.model")
        XCTAssertTrue(waitFor(15) { (picker().value as? String)?.hasPrefix("GPT-6 Luna") ?? false },
                      "the new chat is on GPT-6 Luna: \(String(describing: picker().value))\n\(app.debugDescription)")
        XCTAssertTrue(waitFor(10) { self.chips(app).count == before.count + 1 }, "one more tab: \(chips(app))")
        XCTAssertTrue(chips(app).contains("t-claude"), "the Claude chat is still there")
        attach(app, "started-\(look)-4-new-codex-chat")
    }

    // MARK: One row per agent

    /// Aziz, 2026-12-17: the list showed "Claude Code (claude-sr)", "Codex (codex-acp)", "chief" and
    /// "unii" side by side, "a ton of things I've never heard of". A Mac with a second launcher of
    /// Claude and of Codex and one of no known agent: Codex is listed once, as "Codex", and Claude
    /// (the chat's own) not at all; the other launchers are under More Agents, by the Mac's names.
    @MainActor
    private func eachAgentOnce(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launchTab(look, environment: ["CMUX_MOBILE_DEMO_MAC_CATALOG": try Self.catalogWithLaunchers()])
        defer { app.terminate() }
        openPicker(app)
        let codex = agentRow(app, "Codex")
        XCTAssertTrue(codex.waitForExistence(timeout: 5), "Codex is listed\n\(app.debugDescription)")
        pause(0.6)
        attach(app, "agents-\(look)-1-menu")
        XCTAssertEqual(codex.label, "Codex", "by its plain name")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Codex'")).count, 1, "Codex once")
        XCTAssertFalse(agentRow(app, "Claude Code (claude-sr)").exists, "a second Claude launcher is not in the list")
        XCTAssertFalse(agentRow(app, "unii").exists, "an unknown launcher is not in the list")
        let more = app.buttons.matching(NSPredicate(format: "label == 'More Agents'")).firstMatch
        XCTAssertTrue(more.exists, "More Agents holds the rest\n\(app.debugDescription)")
        more.tap()
        XCTAssertTrue(agentRow(app, "unii").waitForExistence(timeout: 5), "unii under More Agents\n\(app.debugDescription)")
        XCTAssertTrue(agentRow(app, "Codex (codex-acp)").exists, "the second Codex launcher under More Agents")
        XCTAssertTrue(agentRow(app, "Claude Code (claude-sr)").exists, "the second Claude launcher under More Agents")
        pause(0.6)
        attach(app, "agents-\(look)-2-more")
    }

    /// The real Mac's catalog plus three launchers: `claude-sr` (Claude), `codex-acp` (Codex), `unii` (none known).
    private static func catalogWithLaunchers() throws -> String {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(MacCatalogFixture.json.utf8)) as? [String: Any])
        var harnesses = try XCTUnwrap(root["harnesses"] as? [String: Any])
        var entries = try XCTUnwrap(harnesses["harnesses"] as? [String: Any])
        let startable: [String: Any] = ["startable": true]
        entries["claude-sr"] = ["family": "claude", "remote": startable]
        entries["codex-acp"] = ["family": "codex", "remote": startable]
        entries["unii"] = ["family": "unii", "remote": startable]
        harnesses["harnesses"] = entries
        root["harnesses"] = harnesses
        return String(decoding: try JSONSerialization.data(withJSONObject: root), as: UTF8.self)
    }

    // MARK: Fork Conversation…

    @MainActor
    private func fork(dark: Bool, refused: Bool) throws {
        let look = dark ? "dark" : "light"
        let name = refused ? "fork-refused" : "fork"
        let app = launchTab(look, environment: refused ? ["CMUX_MOBILE_MOCK_FORK_FAIL": Self.forkRefusal] : [:])
        defer { app.terminate() }
        let before = chips(app)
        openPicker(app)
        let row = forkRow(app)
        let listed = row.waitForExistence(timeout: 5)
        pause(0.6)
        attach(app, "\(name)-\(look)-1-menu")
        XCTAssertTrue(listed, "Fork Conversation… in the picker's menu\n\(app.debugDescription)")
        row.tap()
        let newTab = app.buttons["In a New Tab"].firstMatch
        XCTAssertTrue(newTab.waitForExistence(timeout: 5), "where the copy opens\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["To the Right"].firstMatch.exists, "beside the chat too")
        XCTAssertTrue(app.buttons["In a New Workspace"].firstMatch.exists, "or a new workspace")
        attach(app, "\(name)-\(look)-2-destinations")
        newTab.tap()
        if refused {
            let words = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", Self.forkRefusal)).firstMatch
            XCTAssertTrue(words.waitForExistence(timeout: 10), "the Mac's words for the refusal\n\(app.debugDescription)")
            XCTAssertEqual(activeChip(app), "t-claude", "the chat stays the page")
            XCTAssertEqual(chips(app).count, before.count, "no tab opened")
            attach(app, "\(name)-\(look)-3-refused")
        } else {
            XCTAssertTrue(waitFor(15) { self.activeChip(app).map { $0 != "t-claude" } ?? false },
                          "the copy is the page: active \(activeChip(app) ?? "-")\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(10) { self.chips(app).count == before.count + 1 }, "one more tab: \(chips(app))")
            pause(0.8)
            attach(app, "\(name)-\(look)-3-copy")
        }
    }

    /// The menu as it opens, unscrolled, with the keyboard up: Fork Conversation… is in view and
    /// takes a tap, above the Mac's three other agents (Codex, Cursor, Antigravity). Below them it
    /// sat under the fold on an iPhone 16e (2026-12-05).
    @MainActor
    private func forkInView(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launchTab(look)
        defer { app.terminate() }
        openPicker(app)
        let row = forkRow(app)
        let listed = row.waitForExistence(timeout: 5)
        pause(0.8)
        attach(app, "fork-top-\(look)-1-menu")
        XCTAssertTrue(listed, "Fork Conversation… in the picker's menu\n\(app.debugDescription)")
        let codex = agentRow(app, "Codex")
        XCTAssertTrue(codex.exists && agentRow(app, "Cursor").exists && agentRow(app, "Antigravity").exists,
                      "the Mac's three other agents are listed\n\(app.debugDescription)")
        XCTAssertTrue(row.isHittable, "Fork Conversation… takes a tap without a scroll: \(row.frame)\n\(app.debugDescription)")
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            XCTAssertLessThanOrEqual(row.frame.maxY, keyboard.frame.minY, "Fork Conversation… is above the keyboard")
        }
        XCTAssertLessThan(row.frame.minY, codex.frame.minY, "Fork Conversation… is above the other agents")
        row.tap()
        XCTAssertTrue(app.buttons["In a New Tab"].firstMatch.waitForExistence(timeout: 5),
                      "a tap asks where the copy opens\n\(app.debugDescription)")
        attach(app, "fork-top-\(look)-2-destinations")
    }

    // MARK: Helpers

    /// The picker menu's row for the Mac's agent `name` ("Codex, Opens a new chat", "Claude Code,
    /// Opus 5.5"). Rows inside a menu Section reach XCUITest without their accessibility identifier,
    /// so they go by label; the chat's own harness row (`agentChat.composer.model.harness`) is not one.
    @MainActor
    private func agentRow(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND identifier != 'agentChat.composer.model.harness'", name)).firstMatch
    }

    /// Fork Conversation… in the picker's menu (in its own Section, so by label too).
    @MainActor
    private func forkRow(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", "Fork Conversation…")).firstMatch
    }

    /// The Claude chat of the mock workspace as a tab (horizontal tabs), on the Mac's catalog.
    @MainActor
    private func launchTab(_ look: String, environment: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_MAC_CATALOG"] = MacCatalogFixture.json
        app.launchEnvironment.merge(environment) { _, new in new }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-tab",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launch()
        XCTAssertTrue(waitFor(30) { self.activeChip(app) != nil }, "the workspace's tabs\n\(app.debugDescription)")
        pause(1.5)
        return app
    }

    /// The open picker menu of the chat on screen.
    @MainActor
    private func openPicker(_ app: XCUIApplication) {
        openComposer(app)
        let picker = onScreen(app, "agentChat.composer.model")
        XCTAssertTrue(waitFor(15) { picker().exists && picker().isEnabled }, "the picker\n\(app.debugDescription)")
        picker().tap()
    }

    /// The open composer of the chat on screen (a started chat's capsule opens on a tap).
    @MainActor
    private func openComposer(_ app: XCUIApplication) {
        let field = onScreen(app, "chat.composer.field", in: app.textViews)
        if waitFor(5, { field().exists }) { return }
        let collapsed = onScreen(app, "agentChat.composer.collapsed")
        if waitFor(5, { collapsed().exists }) { collapsed().tap() }
        XCTAssertTrue(waitFor(10) { field().exists }, "the composer\n\(app.debugDescription)")
    }

    /// The element `id` whose middle is on the screen (the tab's neighbours keep their pages, off it).
    @MainActor
    private func onScreen(_ app: XCUIApplication, _ id: String, in query: XCUIElementQuery? = nil) -> () -> XCUIElement {
        let query = (query ?? app.buttons).matching(identifier: id)
        return {
            let screen = app.frame
            return query.allElementsBoundByIndex.first { element in
                let f = element.frame
                return !f.isEmpty && screen.contains(CGPoint(x: f.midX, y: f.midY))
            } ?? query.firstMatch
        }
    }

    @MainActor
    private func chips(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .map { $0.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") }
    }

    @MainActor
    private func activeChip(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    @MainActor
    private func send(_ message: String, in app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer\n\(app.debugDescription)")
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
        field.typeText(message)
        app.buttons["Send"].firstMatch.tap()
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
