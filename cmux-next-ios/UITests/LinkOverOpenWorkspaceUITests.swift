import XCTest

/// A cmux link (the path a tapped notification takes) to another workspace's tab while a
/// workspace page is up opens that workspace's page, filled in, and it stays.
///
/// t13 L1 (2026-12-05, an ios-live pair): with a terminal page up, `cmux://tab/<id>` of another
/// workspace left a black page with only the system Back button ("Workspaces") and the root tab
/// bar, forever: no terminal, no composer. The same link from the Workspaces list (no page up)
/// opened at once. On mock data: workspace n is `ws_` + n, its tab m is `tab_` + (16n + m)
/// (`AppStore.mockLinkIDs`).
final class LinkOverOpenWorkspaceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    static func id(_ prefix: String, _ number: Int) -> String { prefix + String(format: "%032x", number) }

    /// Terminal tabs of three mock workspaces, and an agent tab of the first.
    static let cmuxZsh = (url: "cmux://tab/\(id("tab_", 17))", workspace: "ws-cmux")
    static let webDev = (url: "cmux://tab/\(id("tab_", 33))", workspace: "ws-web")
    static let iosBuild = (url: "cmux://tab/\(id("tab_", 48))", workspace: "ws-ios")
    static let cmuxClaude = (url: "cmux://tab/\(id("tab_", 16))", workspace: "ws-cmux")

    @MainActor
    func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-tabbar-probe"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "shell\n\(app.debugDescription)")
        app.tabBars.buttons["Workspaces"].tap()
        return app
    }

    /// The workspace's page is on screen and stays: its container, no system navigation bar's
    /// Back (the page draws its own chrome), no New Task button (it shows only on the list), and
    /// the tab bar is not drawn.
    @MainActor
    func expectPage(_ app: XCUIApplication, _ workspace: String, _ step: String) {
        let page = app.descendants(matching: .any)["workspace.\(workspace)"]
        let shown = page.waitForExistence(timeout: 15)
        // A page that showed must still be there a moment later (the blank page came within 50 ms).
        let stays = shown && XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: page)],
                                              timeout: 3) != .completed
        let blankBack = app.navigationBars.buttons["BackButton"].exists
        let newTask = app.buttons["workspaces.newTask"].exists
        let probe = (app.staticTexts["shell.tabbar.probe"].firstMatch.value as? String) ?? "no probe"
        let ok = shown && stays && !blankBack && !newTask && probe.hasPrefix("gone")
        print("CMUX_LINK_OVER_PAGE \(step) \(workspace): \(ok ? "ok" : "BLANK") shown=\(shown) stays=\(stays) back=\(blankBack) newTask=\(newTask) [\(probe)]")
        attach(app, ok ? step : "FAIL-\(step)")
        XCTAssertTrue(shown, "\(step): workspace.\(workspace) never showed\n\(app.debugDescription)")
        XCTAssertTrue(stays, "\(step): workspace.\(workspace) went away")
        XCTAssertFalse(blankBack, "\(step): a page with the system Back button (the blank page)")
        XCTAssertFalse(newTask, "\(step): New Task shows, so the shell thinks the list is on screen")
        XCTAssertTrue(probe.hasPrefix("gone"), "\(step): the tab bar is drawn over the page [\(probe)]")
    }

    /// A link from the list, then links to other workspaces (and another tab of the same one)
    /// while a page is up, as a notification tapped in the app opens them.
    @MainActor
    func testLinkWhileAWorkspaceIsUpOpensItsPage() {
        let app = launch()
        app.open(URL(string: Self.cmuxZsh.url)!)
        expectPage(app, Self.cmuxZsh.workspace, "01-from-list")
        for (index, link) in [Self.webDev, Self.iosBuild, Self.cmuxZsh, Self.cmuxClaude].enumerated() {
            app.open(URL(string: link.url)!)
            expectPage(app, link.workspace, String(format: "%02d-over-page", index + 2))
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
