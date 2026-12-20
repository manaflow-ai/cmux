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
    @MainActor func testStartedChatPickerListsItsModelsLight() throws { try startedChat(dark: false) }
    @MainActor func testStartedChatPickerListsItsModelsDark() throws { try startedChat(dark: true) }
    @MainActor func testForkFromComposerLight() throws { try fork(dark: false, refused: false) }
    @MainActor func testForkFromComposerDark() throws { try fork(dark: true, refused: false) }
    @MainActor func testForkRefusedShowsTheMacsWordsLight() throws { try fork(dark: false, refused: true) }
    @MainActor func testForkRefusedShowsTheMacsWordsDark() throws { try fork(dark: true, refused: true) }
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
        // One row per provider, each opening its models (Aziz, 2026-12-19): Claude, the chat's own,
        // first with its model under its name; Codex opens its models.
        XCTAssertTrue(provider(app, "Claude Code").waitForExistence(timeout: 5), "the chat's own provider\n\(app.debugDescription)")
        pause(0.6)
        attach(app, "empty-\(look)-2-providers")
        XCTAssertEqual(providers(app, "Claude Code").count, 1, "the chat's own harness is listed once")
        let cursor = provider(app, "Cursor")
        XCTAssertTrue(cursor.exists, "Cursor is listed too")
        XCTAssertTrue(cursor.isEnabled, "T45: a harness an older acpmux called not startable is offered")
        XCTAssertFalse(cursor.label.contains("Not available from here"), "no phone-side refusal: \(cursor.label)")
        XCTAssertTrue(provider(app, "Antigravity").exists, "Antigravity is listed")
        let codex = provider(app, "Codex")
        XCTAssertTrue(codex.exists, "Codex is listed\n\(app.debugDescription)")
        codex.tap()
        let luna = app.buttons["GPT-6 Luna"].firstMatch
        XCTAssertTrue(luna.waitForExistence(timeout: 5), "Codex's models open from its row\n\(app.debugDescription)")
        // The Mac's older Codex releases (out of its `topModels`) are one submenu further.
        let older = app.buttons.matching(NSPredicate(format: "label == 'Older Models'")).firstMatch
        XCTAssertTrue(older.exists, "Codex's older releases\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["GPT-5.5"].firstMatch.exists, "an older release is not among the current ones")
        pause(0.6)
        attach(app, "empty-\(look)-3-codex-models")
        older.tap()
        XCTAssertTrue(app.buttons["GPT-5.5"].firstMatch.waitForExistence(timeout: 5), "GPT-5.5 under Older Models\n\(app.debugDescription)")
        pause(0.6)
        attach(app, "empty-\(look)-3b-codex-older-models")
        // Closed and opened again, back to Codex's current models.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        pause(0.6)
        picker().tap()
        XCTAssertTrue(provider(app, "Codex").waitForExistence(timeout: 5), "the providers again\n\(app.debugDescription)")
        provider(app, "Codex").tap()
        XCTAssertTrue(luna.waitForExistence(timeout: 5), "Codex's models again\n\(app.debugDescription)")
        luna.tap()
        XCTAssertTrue(waitFor(5) { (picker().value as? String)?.hasPrefix("GPT-6 Luna") ?? false },
                      "the picked model shows: \(String(describing: picker().value))")
        let field = app.textViews["chat.composer.field"]
        // The empty field's accessibility label is its placeholder (`ComposerReturnTextView`).
        XCTAssertTrue(waitFor(5) { field.label.contains("Ask Codex") }, "the field asks Codex: \(field.label)")
        attach(app, "empty-\(look)-4-codex-picked")

        // The menu now offers Claude Code as the other one.
        picker().tap()
        XCTAssertTrue(provider(app, "Codex").waitForExistence(timeout: 5), "Codex, the chat's own now\n\(app.debugDescription)")
        XCTAssertEqual(providers(app, "Codex").count, 1, "Codex once")
        XCTAssertTrue(provider(app, "Claude Code").exists, "Claude Code is listed now")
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

    /// Aziz, 2026-12-19: "have each provider be an arrow which opens into an additional menu with
    /// model selection", a checkmark on the provider whose model is selected and on the model. A
    /// started chat's picker lists one row per provider, the chat's own first; its submenu has the
    /// chat's models, the one in force checked. No Mode, no Fork Conversation… (the chat's menu has both).
    @MainActor
    private func startedChat(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launchTab(look)
        defer { app.terminate() }
        XCTAssertEqual(activeChip(app), "t-claude", "the Claude chat is the page")
        openPicker(app)
        let current = (onScreen(app, "agentChat.composer.model")().value as? String)?.components(separatedBy: ", ").first ?? ""
        let own = provider(app, "Claude Code")
        XCTAssertTrue(own.waitForExistence(timeout: 5), "the chat's provider\n\(app.debugDescription)")
        pause(0.6)
        attach(app, "started-\(look)-1-providers")
        XCTAssertTrue(provider(app, "Codex").exists, "Codex is a provider row too\n\(app.debugDescription)")
        XCTAssertTrue(provider(app, "Cursor").exists, "and Cursor")
        XCTAssertFalse(forkRow(app).exists, "no Fork Conversation… in the picker")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == 'Mode' OR label BEGINSWITH 'Mode,'")).firstMatch.exists, "no Mode in the picker")
        XCTAssertFalse(app.staticTexts["New Chat With"].firstMatch.exists, "no New Chat With section")
        own.tap()
        let row = app.buttons.matching(NSPredicate(format: "label == %@", current)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the current model \(current) is in Claude's menu\n\(app.debugDescription)")
        XCTAssertTrue(row.isSelected, "and checked")
        XCTAssertTrue(app.buttons["Sonnet 5.5"].firstMatch.exists, "with Claude's other models")
        pause(0.6)
        attach(app, "started-\(look)-2-claude-models")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        pause(0.6)
        XCTAssertTrue(openTabMenu(app), "the chat's menu opens\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["tabs.tabMenu.chat.mode"].firstMatch.exists
                      || app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.tabMenu.chat.mode.'")).firstMatch.exists,
                      "the chat's menu has the mode\n\(app.debugDescription)")
        attach(app, "started-\(look)-3-tab-menu-mode")
    }

    // MARK: One row per agent

    /// Aziz, 2026-12-17: the list showed "Claude Code (claude-sr)", "Codex (codex-acp)", "chief" and
    /// "unii" side by side, "a ton of things I've never heard of". In a chat that has not started
    /// (where a pick makes the agent this chat's): A Mac with a second launcher of
    /// Claude and of Codex and one of no known agent: Codex is listed once, as "Codex", and Claude
    /// (the chat's own) not at all; the other launchers are under More Agents, by the Mac's names.
    @MainActor
    private func eachAgentOnce(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launchNewChat(look, catalog: try Self.catalogWithLaunchers())
        defer { app.terminate() }
        openPicker(app)
        XCTAssertTrue(provider(app, "Codex").waitForExistence(timeout: 5), "Codex is listed\n\(app.debugDescription)")
        pause(0.6)
        attach(app, "agents-\(look)-1-menu")
        XCTAssertEqual(providers(app, "Codex").count, 1, "Codex once, by its plain name")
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
        XCTAssertTrue(openTabMenu(app), "the chat's menu opens\n\(app.debugDescription)")
        let row = app.buttons["tabs.tabMenu.fork-conversation"].firstMatch
        let listed = row.waitForExistence(timeout: 5)
        pause(0.6)
        attach(app, "\(name)-\(look)-1-menu")
        XCTAssertTrue(listed, "Fork Conversation… in the chat's menu\n\(app.debugDescription)")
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

    // MARK: Helpers

    /// A chat that has not started, on the Mac's catalog `catalog` (the empty Claude tab).
    @MainActor
    private func launchNewChat(_ look: String, catalog: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_START_SCRIPT"] = "bound"
        app.launchEnvironment["CMUX_MOBILE_START_TAB"] = "t-claude"
        app.launchEnvironment["CMUX_MOBILE_DEMO_MAC_CATALOG"] = catalog
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "start-on-send",
                                "-cmuxMobile.settings.appearance", look]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        return app
    }

    /// The tab's menu (a tap on the active chip opens its drawer).
    @MainActor
    private func openTabMenu(_ app: XCUIApplication) -> Bool {
        if app.keyboards.firstMatch.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap(); pause(0.6) }
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        guard strip.waitForExistence(timeout: 5) else { return false }
        let active = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.first { $0.isSelected }
        let x = active?.frame.midX ?? app.frame.midX
        for _ in 0..<3 {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: strip.frame.midY)).tap()
            if app.buttons["tabs.tabDrawer.close"].waitForExistence(timeout: 3) { pause(0.5); return true }
            pause(1.6)
        }
        return false
    }

    /// The picker menu's row for the Mac's agent `name` ("Codex, Opens a new chat", "Claude Code,
    /// Opus 5.5"). Rows inside a menu Section reach XCUITest without their accessibility identifier,
    /// so they go by label; the chat's own harness row (`agentChat.composer.model.harness`) is not one.
    @MainActor
    private func agentRow(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND identifier != 'agentChat.composer.model.harness'", name)).firstMatch
    }

    /// The picker's provider row `name` ("Claude", "Codex"), by label: a menu's rows reach XCUITest
    /// without their identifiers. The chat's own has its model as a subtitle ("Claude, Opus 5.5").
    @MainActor
    private func providers(_ app: XCUIApplication, _ name: String) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "(label == %@ OR label BEGINSWITH %@) AND identifier != 'agentChat.composer.model'", name, "\(name),"))
    }

    @MainActor
    private func provider(_ app: XCUIApplication, _ name: String) -> XCUIElement { providers(app, name).firstMatch }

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
