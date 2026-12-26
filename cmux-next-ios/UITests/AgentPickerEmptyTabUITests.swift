import XCTest

/// Aziz, 2026-12-04: "at the moment I can't see the model / effort / etc picker in the composer bar
/// unless I send a message first in GUI chat for agents on iOS. resolve this so that it shows even
/// when the GUI tab is empty", and "make sure all the real picker values are fetched from the Mac
/// beforehand".
///
/// An agent tab no one sent a message in (`-cmux-mobile-demo start-on-send`: a scripted Mac whose
/// catalog is a real Mac's `_acpmux/harnesses` and `_acpmux/models` replies, ``MacCatalogFixture``,
/// answered after `CMUX_MOBILE_DEMO_CATALOG_DELAY` seconds). Before any message the composer's
/// picker shows it loads, then the Mac's values: every model and effort level on screen is one the
/// Mac reported, and the model and effort in force are its start values. A model and effort picked
/// before the first message are what the started chat runs. Claude Code and Codex, light and dark;
/// each state is a screenshot, and the run's video shows them in order.
final class AgentPickerEmptyTabUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: The Mac's values

    /// What the scripted Mac reported for `harness`: its current models' names, the start model's
    /// name and effort, and each level's name for that model.
    struct Reported {
        var models: [String]
        var startModel: String
        var startEffort: String
        var effortNames: [String: String]
        var levels: [String: [String]]
    }

    static func reported(_ harness: String) throws -> Reported {
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(MacCatalogFixture.json.utf8)) as? [String: Any])
        let entry = try XCTUnwrap(((root["harnesses"] as? [String: Any])?["harnesses"] as? [String: Any])?[harness] as? [String: Any])
        let row = try XCTUnwrap(((root["models"] as? [String: Any])?["harnesses"] as? [[String: Any]])?.first { $0["harness"] as? String == harness })
        let top = row["topModels"] as? [String]
        let models = (row["models"] as? [[String: Any]] ?? []).filter { model in
            let id = model["id"] as? String ?? ""
            return id != "default" && (top?.contains(id) ?? true) && model["unavailable"] == nil
        }
        func name(_ model: [String: Any]) -> String { model["shortName"] as? String ?? model["name"] as? String ?? "" }
        let start = try XCTUnwrap(entry["start"] as? [String: Any])
        let startID = try XCTUnwrap(start["model"] as? String)
        let startModel = try XCTUnwrap(models.first { $0["id"] as? String == startID })
        let options = (entry["reported"] as? [String: Any])?["configOptions"] as? [[String: Any]] ?? []
        let effort = options.first { $0["category"] as? String == "thought_level" }
        var effortNames: [String: String] = [:]
        for option in effort?["options"] as? [[String: Any]] ?? [] {
            if let value = option["value"] as? String { effortNames[value] = option["name"] as? String ?? value }
        }
        var levels: [String: [String]] = [:]
        for model in models { levels[name(model)] = model["efforts"] as? [String] ?? [] }
        return Reported(models: models.map(name), startModel: name(startModel), startEffort: try XCTUnwrap(start["effort"] as? String),
                        effortNames: effortNames, levels: levels)
    }

    // MARK: Tests

    // One test per harness and appearance, so each shows (and, before the fix, fails) on its own.

    @MainActor
    func testClaudeLight() throws {
        try claude(dark: false)
    }

    @MainActor
    func testClaudeDark() throws {
        try claude(dark: true)
    }

    @MainActor
    func testCodexLight() throws {
        try codex(dark: false)
    }

    @MainActor
    func testCodexDark() throws {
        try codex(dark: true)
    }

    @MainActor
    func testOnlyTheEndpointThatNeedsAnInferenceChoiceIsHidden() {
        let catalog = """
        {"harnesses":{"defaultHarness":"cmux","harnesses":{
          "claude":{"family":"claude","start":{"model":"opus"}},
          "cmux":{"displayName":"Hosted models","particle":true,"endpoint":true,"requiresInferenceMode":true},
          "cmux-models":{"displayName":"Custom endpoint","particle":true,"endpoint":true}}},
         "models":{"harnesses":[
          {"harness":"claude","models":[{"id":"opus","name":"Opus"}]},
          {"harness":"cmux","models":[{"id":"particle-ai/particle-1","name":"Particle-1"}]},
          {"harness":"cmux-models","models":[{"id":"particle-ai/particle-1","name":"Particle-1"}]}]}}
        """
        let app = launch(tab: "t-claude", dark: false, catalog: catalog)
        defer { app.terminate() }
        openComposer(app)
        let picker = app.buttons["agentChat.composer.model"].firstMatch
        XCTAssertTrue(wait(picker, predicate: NSPredicate(format: "value BEGINSWITH 'Opus'"), timeout: 20))
        picker.tap()
        XCTAssertTrue(row(app, "Custom endpoint").waitForExistence(timeout: 5))
        attach(app, "new-chat-custom-endpoint")
        XCTAssertFalse(row(app, "Hosted models").exists)
        row(app, "Custom endpoint").tap()
        XCTAssertTrue(app.buttons["Particle-1"].firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    private func claude(dark: Bool) throws {
        try run(tab: "t-claude", harness: "Claude", mac: try Self.reported("claude"), pickModel: "Sonnet 5.5",
                pickEffort: "high", message: "Fix the failing build", dark: dark)
    }

    @MainActor
    private func codex(dark: Bool) throws {
        try run(tab: "t-codex", harness: "Codex", mac: try Self.reported("codex"), pickModel: "GPT-6 Luna",
                pickEffort: "high", message: "Fix the pricing page", dark: dark)
    }

    // MARK: The walk

    @MainActor
    private func run(tab: String, harness: String, mac: Reported, pickModel: String, pickEffort: String,
                     message: String, dark: Bool) throws {
        let mode = dark ? "dark" : "light"
        let shot = "\(tab.dropFirst(2))-\(mode)"
        let app = launch(tab: tab, dark: dark)
        openComposer(app)
        let picker = app.buttons["agentChat.composer.model"].firstMatch
        // Empty tab, the Mac not answered yet: the picker is there, and says it loads.
        XCTAssertTrue(picker.waitForExistence(timeout: 20), "the picker shows on an empty tab\n\(app.debugDescription)")
        XCTAssertEqual(picker.value as? String, "Loading", "it loads until the Mac answers")
        attach(app, "\(shot)-1-empty-loading")
        // The Mac answered: its start model on the picker, its start effort on the effort chip
        // beside it (its own picker, as the Workspaces list's inline composer draws it).
        let startEffortName = mac.effortNames[mac.startEffort] ?? mac.startEffort
        let effort = app.buttons["agentChat.composer.effort"].firstMatch
        XCTAssertTrue(wait(picker, predicate: Self.names(mac.startModel), timeout: 15),
                      "the Mac's start model: \(String(describing: picker.value))")
        XCTAssertTrue(wait(effort, predicate: NSPredicate(format: "label == %@", "Effort, \(startEffortName)"), timeout: 5),
                      "the Mac's start effort on its own chip: \(effort.label)")
        XCTAssertTrue(app.staticTexts[message].exists == false, "nothing was sent")
        attach(app, "\(shot)-2-empty-mac-values")
        // The menu: the harness and its models; the effort is its own chip, not a row here.
        picker.tap()
        XCTAssertTrue(row(app, harness).waitForExistence(timeout: 5), "the \(harness) row\n\(app.debugDescription)")
        XCTAssertFalse(row(app, "Effort").exists, "no Effort row in the model menu")
        attach(app, "\(shot)-3-menu")
        // The models: exactly the Mac's.
        row(app, harness).tap()
        for name in mac.models {
            XCTAssertTrue(app.buttons[name].firstMatch.waitForExistence(timeout: 5), "the Mac's model \(name) is listed\n\(app.debugDescription)")
        }
        XCTAssertFalse(app.buttons["Default (Claude Code's choice)"].exists, "no stand-in row")
        attach(app, "\(shot)-4-models")
        app.buttons[pickModel].firstMatch.tap()
        pause(0.8)
        // The effort levels of the picked model: exactly the Mac's (the model's own one marked
        // "(Default)"), on the effort chip's menu.
        XCTAssertTrue(effort.waitForExistence(timeout: 5), "the effort chip")
        effort.tap()
        let levels = mac.levels[pickModel] ?? []
        XCTAssertFalse(levels.isEmpty, "the Mac reported levels for \(pickModel)")
        for level in levels {
            let name = mac.effortNames[level] ?? level
            XCTAssertTrue(Self.level(app, name).waitForExistence(timeout: 5), "the Mac's level \(name)\n\(app.debugDescription)")
        }
        // The effort option's own "Default" is not a level of the model.
        XCTAssertFalse(app.buttons["Default"].exists, "only the model's levels")
        attach(app, "\(shot)-5-efforts")
        let effortName = mac.effortNames[pickEffort] ?? pickEffort
        Self.level(app, effortName).tap()
        XCTAssertTrue(wait(picker, predicate: Self.names(pickModel), timeout: 5),
                      "the picked model shows before anything is sent: \(String(describing: picker.value))")
        XCTAssertTrue(wait(effort, predicate: NSPredicate(format: "label == %@", "Effort, \(effortName)"), timeout: 5),
                      "the picked effort shows before anything is sent: \(effort.label)")
        attach(app, "\(shot)-6-picked")
        // The first message: the chat starts on the Mac with the picks, and runs them.
        send(message, in: app)
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 5), "the message shows at once")
        XCTAssertTrue(text(app, "Starting").waitForNonExistence(timeout: 30), "the chat starts\n\(app.debugDescription)")
        openComposer(app)
        // The started chat's own report (it names its mode too): the picked model and effort.
        XCTAssertTrue(wait(picker, predicate: Self.names(pickModel), timeout: 15),
                      "the started chat runs the picked model: \(String(describing: picker.value))")
        XCTAssertTrue(wait(effort, predicate: NSPredicate(format: "label == %@", "Effort, \(effortName)"), timeout: 15),
                      "the started chat runs the picked effort: \(effort.label)")
        attach(app, "\(shot)-7-started-with-picks")
        // The model menu lists models only: no Mode row (Aziz, 2026-12-18: "this should just be a
        // simple list of all models").
        picker.tap()
        XCTAssertTrue(row(app, pickModel).waitForExistence(timeout: 5), "the picked model is in the menu\n\(app.debugDescription)")
        XCTAssertFalse(row(app, "Mode").exists, "no Mode row in the model menu\n\(app.debugDescription)")
        attach(app, "\(shot)-8-menu-started")
        app.terminate()
    }

    // MARK: Helpers

    @MainActor
    private func launch(tab: String, dark: Bool, catalog: String = MacCatalogFixture.json) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_START_SCRIPT"] = "bound"
        app.launchEnvironment["CMUX_MOBILE_START_PAUSE"] = "3"
        app.launchEnvironment["CMUX_MOBILE_START_TAB"] = tab
        app.launchEnvironment["CMUX_MOBILE_DEMO_MAC_CATALOG"] = catalog
        // Long enough to see and picture the loading picker.
        app.launchEnvironment["CMUX_MOBILE_DEMO_CATALOG_DELAY"] = "6"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "start-on-send",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        app.launch()
        return app
    }

    /// The open composer (the picker sits in it, not in the collapsed capsule).
    @MainActor
    private func openComposer(_ app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"]
        if field.waitForExistence(timeout: 10) { return }
        let collapsed = app.buttons["agentChat.composer.collapsed"]
        if collapsed.waitForExistence(timeout: 5) { collapsed.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer\n\(app.debugDescription)")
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

    /// The picker's value names `model` (and, after it, the mode when one is named).
    static func names(_ model: String) -> NSPredicate {
        NSPredicate(format: "value == %@ OR value BEGINSWITH %@", model, "\(model), ")
    }

    /// A level of the open effort menu: its name, or its name marked "(Default)".
    @MainActor
    static func level(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", name, "\(name) (Default)")).firstMatch
    }

    /// A row of the open picker menu, never the picker button behind it.
    @MainActor
    private func row(_ app: XCUIApplication, _ prefix: String) -> XCUIElement {
        // Never the effort chip either ("Effort, High" starts with "Effort").
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND identifier != %@ AND identifier != %@",
                                         prefix, "agentChat.composer.model", "agentChat.composer.effort")).firstMatch
    }

    @MainActor
    private func wait(_ element: XCUIElement, value: String, timeout: TimeInterval) -> Bool {
        wait(element, predicate: NSPredicate(format: "value == %@", value), timeout: timeout)
    }

    @MainActor
    private func wait(_ element: XCUIElement, predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func text(_ app: XCUIApplication, _ fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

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
