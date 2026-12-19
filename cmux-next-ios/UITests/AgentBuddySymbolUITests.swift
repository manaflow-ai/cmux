import XCTest

/// Buddy (`cmux.buddy`, the terminal's block cursor with two eyes cut out) is the agent's mark
/// everywhere the four-point sparkle was (Aziz, 2026-12-15). Each surface that draws it, in light
/// and dark, at small, default, large and Accessibility text sizes; the screenshots
/// (`buddy-<surface>-<look>-<size>`) are the review set:
///
/// - `compose`: the New Workspace panel with New Agent Chat (since 2026-12-17 the trio of the
///   person's most used agents, `AgentTrioMark`, not buddy), and New Agent Workspace opened to its
///   agents (Claude and Codex draw their own marks).
/// - `rowmenu`: a workspace row's long-press menu, which lists its tabs by symbol.
/// - `strip`, `drawer`, `palette`: an agent tab's chip, its tab drawer, and the Command Palette's
///   tab rows and Ask in New Agent Chat. A Claude or Codex tab draws its agent's logo
///   (`cmux.agent.claude`, `cmux.agent.codex`); buddy is the mark of an agent without one.
/// - `newtab`: the Safari layout's tab overview with its (+) menu open (New Agent Chat draws the
///   agents' trio; buddy stays the mark of an agent tab with no logo).
/// - `feed`: the Feed's "Asked you" caption over an agent's quoted request.
final class AgentBuddySymbolUITests: XCTestCase {
    private static let sizes = [
        ("S", "UICTContentSizeCategoryS"), ("L", "UICTContentSizeCategoryL"),
        ("XXXL", "UICTContentSizeCategoryXXXL"), ("AX3", "UICTContentSizeCategoryAccessibilityXXXL"),
    ]

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testWorkspacesLight() { each("light", workspaces) }
    @MainActor func testWorkspacesDark() { each("dark", workspaces) }
    @MainActor func testTabsLight() { each("light", tabs) }
    @MainActor func testTabsDark() { each("dark", tabs) }
    @MainActor func testFeedLight() { each("light", feed) }
    @MainActor func testFeedDark() { each("dark", feed) }

    @MainActor
    private func each(_ look: String, _ body: (String, String, String) -> Void) {
        for (size, category) in Self.sizes { body(look, size, category) }
    }

    /// The Workspaces list's long-press menu on the strip workspace, then (a new launch) the New Workspace panel.
    @MainActor
    private func workspaces(_ look: String, _ size: String, _ category: String) {
        let app = launch(look, category, environment: ["CMUX_MOBILE_MOCK_STRIP": "1"],
                         arguments: ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-reset-folder-access"])
        defer { app.terminate() }
        let row = app.buttons["workspace.row.ws-strip"]
        if row.waitForExistence(timeout: 30) {
            row.press(forDuration: 1.0)
            pause(1.2)
            shot(app, "rowmenu", look, size)
        } else {
            XCTFail("strip workspace row (\(look) \(size))")
        }
        app.terminate()
        compose(look, size, category)
    }

    /// The New Workspace panel, New Agent Workspace opened to its agents, New Agent Chat (the agent's
    /// own chat, as a live Mac offers it) above it.
    @MainActor
    private func compose(_ look: String, _ size: String, _ category: String) {
        let app = launch(look, category, environment: ["CMUX_MOBILE_MOCK_STRIP": "1"],
                         arguments: ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-reset-folder-access", "-cmux-mobile-agent-chats"])
        defer { app.terminate() }
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        guard new.waitForExistence(timeout: 15) else { return XCTFail("New Workspace button (\(look) \(size))") }
        new.tap()
        let agent = app.buttons.matching(identifier: "workspaces.newAgentWorkspace").firstMatch
        if agent.waitForExistence(timeout: 5) {
            agent.tap()
            pause(0.8)
        }
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspaces.newAgentWorkspace'")).firstMatch.exists,
                      "an agent workspace row (\(look) \(size))")
        pause(0.6)
        shot(app, "compose", look, size)
    }

    /// The strip workspace's agent tab: its chip, its tab drawer, and the Command Palette.
    @MainActor
    private func tabs(_ look: String, _ size: String, _ category: String) {
        let app = launch(look, category, environment: ["CMUX_MOBILE_MOCK_STRIP": "1"],
                         arguments: ["-cmux-mobile-tab", "workspaces", "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                     "-devswitch.shell.toolbarPlacement", "top"])
        defer { app.terminate() }
        let row = app.buttons["workspace.row.ws-strip"]
        guard row.waitForExistence(timeout: 30) else { return XCTFail("strip workspace row (\(look) \(size))") }
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        guard strip.waitForExistence(timeout: 15) else { return XCTFail("tab strip (\(look) \(size))") }
        let chip = app.buttons["tabs.strip.chip.t-strip-wellbeing"].firstMatch
        if chip.waitForExistence(timeout: 5), !chip.isSelected { chip.tap() }
        pause(1.5)
        shot(app, "strip", look, size)
        guard openDrawer(app) else { return XCTFail("tab drawer (\(look) \(size))") }
        shot(app, "drawer", look, size)
        let palette = app.buttons["tabs.tabMenu.palette.open"].firstMatch
        guard palette.waitForExistence(timeout: 5) else { return XCTFail("Command Palette row (\(look) \(size))") }
        palette.tap()
        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.searchFields.firstMatch
        guard field.waitForExistence(timeout: 5) else { return XCTFail("palette field (\(look) \(size))") }
        field.typeText("well")
        pause(1.2)
        shot(app, "palette", look, size)
        app.terminate()
        newTab(look, size, category)
    }

    /// The Safari layout's tab overview, its (+) opened: New Agent Chat with the agents' trio, Launch Claude
    /// Teams and Launch Codex Teams with their logos (each drawn by `Image(tabsSymbol:)`).
    @MainActor
    private func newTab(_ look: String, _ size: String, _ category: String) {
        let app = launch(look, category, environment: ["CMUX_MOBILE_MOCK_STRIP": "1"],
                         arguments: ["-cmux-mobile-tab", "workspaces", "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                     "-devswitch.shell.toolbarPlacement", "top",
                                     "-devswitch.features.claudeTeams", "on", "-devswitch.features.codexTeams", "on"])
        defer { app.terminate() }
        let row = app.buttons["workspace.row.ws-strip"]
        guard row.waitForExistence(timeout: 30) else { return XCTFail("strip workspace row (\(look) \(size))") }
        row.tap()
        let tabs = app.buttons["Tabs"].firstMatch
        guard tabs.waitForExistence(timeout: 15) else { return XCTFail("Tabs button (\(look) \(size))") }
        tabs.tap()
        let new = app.descendants(matching: .any)["tabs.overview.new"].firstMatch
        guard new.waitForExistence(timeout: 10) else { return XCTFail("tab overview (+) (\(look) \(size))") }
        pause(1.0)
        new.tap()
        pause(1.2)
        XCTAssertTrue(app.buttons["New Agent Chat"].firstMatch.exists, "(+) lists New Agent Chat (\(look) \(size))")
        shot(app, "newtab", look, size)
    }

    /// The Feed's seeded events: event 7 quotes an agent's request under "Asked you".
    @MainActor
    private func feed(_ look: String, _ size: String, _ category: String) {
        let app = launch(look, category, environment: ["CMUX_MOBILE_FEED_STRESS": "24"],
                         arguments: ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on"])
        defer { app.terminate() }
        // Event 7 is the first that quotes an agent's request (`FeedStore.stressItems`).
        let row = app.descendants(matching: .any)["feed.row.stress-7"].firstMatch
        pause(3)
        func shown() -> Bool { row.exists && row.frame.minY > 120 && row.frame.minY < app.frame.height * 0.75 }
        for _ in 0..<20 where !shown() {
            if row.exists, row.frame.minY <= 120 {
                app.swipeDown(velocity: .slow)
            } else {
                app.swipeUp(velocity: .slow)
            }
            pause(0.8)
        }
        XCTAssertTrue(shown(), "the event quoting an agent (\(look) \(size))")
        shot(app, "feed", look, size)
    }

    @MainActor
    private func launch(_ look: String, _ category: String, environment: [String: String], arguments: [String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launchArguments += arguments + [
            "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
            "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light", "-UIPreferredContentSizeCategoryName", category,
        ]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func openDrawer(_ app: XCUIApplication) -> Bool {
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        guard strip.waitForExistence(timeout: 5) else { return false }
        let active = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.first { $0.isSelected }
        let x = active?.frame.midX ?? app.frame.midX
        for _ in 0..<3 {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: strip.frame.midY)).tap()
            if app.buttons["tabs.tabDrawer.close"].waitForExistence(timeout: 3) {
                pause(0.5)
                return true
            }
            pause(1.6)
        }
        return false
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ surface: String, _ look: String, _ size: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "buddy-\(surface)-\(look)-\(size)"
        a.lifetime = .keepAlways
        add(a)
    }
}
