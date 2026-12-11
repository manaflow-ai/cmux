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
    static let cmuxZsh = (url: "cmux://tab/\(id("tab_", 17))", workspace: "ws-cmux", tab: "t-zsh")
    static let webDev = (url: "cmux://tab/\(id("tab_", 33))", workspace: "ws-web", tab: "t-dev")
    static let iosBuild = (url: "cmux://tab/\(id("tab_", 48))", workspace: "ws-ios", tab: "t-ios-build")
    static let cmuxClaude = (url: "cmux://tab/\(id("tab_", 16))", workspace: "ws-cmux", tab: "t-claude")

    /// `restore`: a cold launch that puts the last workspace back (no `-cmux-mobile-tab`).
    @MainActor
    func launch(restore: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += restore ? [] : ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"]
        app.launchArguments += ["-cmux-mobile-tabbar-probe"]
        // The top bar's paged strip: its chips say which tab the page is on.
        app.launchArguments += ["-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        if !restore {
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "shell\n\(app.debugDescription)")
            app.tabBars.buttons["Workspaces"].tap()
        }
        return app
    }

    /// The workspace's page is on screen, on the tab the link names, and stays: its container, the
    /// tab's chip selected, no system navigation bar's Back without the page's Tabs beside it, no New
    /// Task button (it shows only on the list), and the tab bar is not drawn.
    @MainActor
    func expectPage(_ app: XCUIApplication, _ workspace: String, tab: String, _ step: String) {
        let page = app.descendants(matching: .any)["workspace.\(workspace)"]
        let shown = page.waitForExistence(timeout: 15)
        // A page that showed must still be there a moment later (the blank page came within 50 ms).
        let stays = shown && XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: page)],
                                              timeout: 3) != .completed
        let chip = app.buttons["tabs.strip.chip.\(tab)"].firstMatch
        let onTab = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: chip)],
                                     timeout: 10) == .completed
        // A workspace page shows the system bar's Back beside its own Tabs (so a push morphs the bar);
        // the blank page had that Back alone.
        let blankBack = app.navigationBars.buttons["BackButton"].exists && !app.navigationBars.buttons["workspace.tabs"].exists
        let compose = app.buttons["workspaces.new"].firstMatch
        let newTask = compose.exists && compose.isHittable
        let probe = (app.staticTexts["shell.tabbar.probe"].firstMatch.value as? String) ?? "no probe"
        let ok = shown && stays && onTab && !blankBack && !newTask && probe.hasPrefix("gone")
        print("CMUX_LINK_OVER_PAGE \(step) \(workspace)/\(tab): \(ok ? "ok" : "BLANK") shown=\(shown) stays=\(stays) onTab=\(onTab) back=\(blankBack) newTask=\(newTask) [\(probe)]")
        attach(app, ok ? step : "FAIL-\(step)")
        XCTAssertTrue(shown, "\(step): workspace.\(workspace) never showed\n\(app.debugDescription)")
        XCTAssertTrue(stays, "\(step): workspace.\(workspace) went away")
        XCTAssertTrue(onTab, "\(step): the page is not on \(tab), the tab the link names")
        XCTAssertFalse(blankBack, "\(step): a page with the system Back button (the blank page)")
        XCTAssertFalse(newTask, "\(step): the New Workspace compose button shows, so the list is on screen over the page")
        XCTAssertTrue(probe.hasPrefix("gone"), "\(step): the tab bar is drawn over the page [\(probe)]")
    }

    /// A link from the list, then links to other workspaces (and another tab of the same one)
    /// while a page is up, as a notification tapped in the app opens them.
    @MainActor
    func testLinkWhileAWorkspaceIsUpOpensItsPage() {
        let app = launch()
        app.open(URL(string: Self.cmuxZsh.url)!)
        expectPage(app, Self.cmuxZsh.workspace, tab: Self.cmuxZsh.tab, "01-from-list")
        for (index, link) in [Self.webDev, Self.iosBuild, Self.cmuxZsh, Self.cmuxClaude].enumerated() {
            app.open(URL(string: link.url)!)
            expectPage(app, link.workspace, tab: link.tab, String(format: "%02d-over-page", index + 2))
        }
    }

    /// The cold launch the T13 run hit next (a notification tapped while the app is not running):
    /// the app relaunches on the workspace it was left on, and the link arrives over that page.
    @MainActor
    func testLinkOverTheRestoredPageAfterAColdLaunch() {
        let app = launch()
        app.open(URL(string: Self.cmuxZsh.url)!)
        expectPage(app, Self.cmuxZsh.workspace, tab: Self.cmuxZsh.tab, "11-before-relaunch")
        app.terminate()
        let restored = launch(restore: true)
        expectPage(restored, Self.cmuxZsh.workspace, tab: Self.cmuxZsh.tab, "12-restored")
        restored.open(URL(string: Self.iosBuild.url)!)
        expectPage(restored, Self.iosBuild.workspace, tab: Self.iosBuild.tab, "13-link-over-restored")
        restored.open(URL(string: Self.webDev.url)!)
        expectPage(restored, Self.webDev.workspace, tab: Self.webDev.tab, "14-second-link")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
