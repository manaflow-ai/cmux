import XCTest

/// New Agent Chat is the one way to start an agent chat from a menu; "New Agent Chat With…" (a
/// sheet of the Mac's agents and models) is gone (Aziz, 2026-12-19: "Remove all traces of 'New
/// Agent Chat With…' on the iOS app, as it is redundant (New Agent alone suffices)"). Another agent
/// or model is the chat's own composer picker, before or after its first message.
///
/// Each place that listed it now lists New Agent Chat alone: the tab grid's (+), the grid's More ›
/// New, and the Workspaces list's New Workspace panel. Each menu's frame is kept as an attachment.
///
///     ios-live test --ref SHA --arg ui=NewAgentChatOnlyUITests
final class NewAgentChatOnlyUITests: XCTestCase {
    static let retired = "New Agent Chat With"

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.horizontalTabs", "<false/>"] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func openGrid(_ app: XCUIApplication) {
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the strip workspace's row\n\(app.debugDescription)")
        row.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 20), "the workspace's page\n\(app.debugDescription)")
        pause(1.0)
        tabs.tap()
        XCTAssertTrue(app.buttons["tabs.overview.more"].waitForExistence(timeout: 10), "the grid\n\(app.debugDescription)")
        pause(1.0)
    }

    /// Whatever the menu shows that names the retired entry, as a button or as text.
    @MainActor
    private func retired(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", Self.retired)).firstMatch
    }

    @MainActor
    private func newAgentChat(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'New Agent Chat'")).firstMatch
    }

    /// The tab grid's (+): New Agent Chat, and no "New Agent Chat With…".
    @MainActor
    func testGridPlusListsNewAgentChatAlone() {
        let app = launch()
        defer { app.terminate() }
        openGrid(app)
        app.descendants(matching: .any)["tabs.overview.new"].firstMatch.tap()
        XCTAssertTrue(newAgentChat(app).waitForExistence(timeout: 5), "(+) lists New Agent Chat\n\(app.debugDescription)")
        pause(1.2)
        shot(app, "plus-menu")
        XCTAssertFalse(retired(app).exists, "(+) lists no New Agent Chat With…\n\(app.debugDescription)")
    }

    /// The grid's More › New (the (+) options as a submenu): the same.
    @MainActor
    func testGridMoreNewListsNewAgentChatAlone() {
        let app = launch()
        defer { app.terminate() }
        openGrid(app)
        app.buttons["tabs.overview.more"].tap()
        XCTAssertTrue(app.buttons["Close All Tabs"].firstMatch.waitForExistence(timeout: 5), "More's menu\n\(app.debugDescription)")
        pause(1.0)
        let byID = app.buttons["tabs.menu.workspace.newTab"].firstMatch
        let new = byID.exists ? byID : app.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != 'tabs.overview.new'",
                                                                          argumentArray: [["New", "New Tab"]])).firstMatch
        XCTAssertTrue(new.exists, "More › New\n\(app.debugDescription)")
        new.tap()
        XCTAssertTrue(newAgentChat(app).waitForExistence(timeout: 5), "More › New lists New Agent Chat\n\(app.debugDescription)")
        pause(1.2)
        shot(app, "more-new-submenu")
        XCTAssertFalse(retired(app).exists, "More › New lists no New Agent Chat With…\n\(app.debugDescription)")
    }

    /// The Workspaces list's New Workspace panel: New Agent Chat, and no "New Agent Chat With…".
    @MainActor
    func testComposePanelListsNewAgentChatAlone() {
        let app = launch(["-cmux-mobile-reset-folder-access", "-cmux-mobile-agent-chats"])
        defer { app.terminate() }
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace\n\(app.debugDescription)")
        // Here New Workspace's tap starts a workspace at once; its menu opens on a long press.
        new.press(forDuration: 1.0)
        let chat = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspaces.newAgentChat' OR label ==[c] 'New Agent Chat'")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 5), "the panel lists New Agent Chat\n\(app.debugDescription)")
        pause(1.2)
        shot(app, "compose-panel")
        XCTAssertFalse(retired(app).exists, "the panel lists no New Agent Chat With…\n\(app.debugDescription)")
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "new-agent-chat-only-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
