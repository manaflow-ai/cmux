import XCTest

/// T50 (Aziz, 2026-12-05): "when a tab I'm using or workspace I'm using closes while I'm using it on
/// the iOS app, handle it gracefully in the UX". The `closed-*` demos (DemoDriver+ClosedUnderYou)
/// put a page in a state, then the Mac closes what it shows the way the live link delivers it: the
/// close event, then the Mac's list without it.
///
/// What every close must do: the page lands at once (the tab the Mac's own close lands on, or back
/// to Workspaces when the workspace went), never a blank page or a 10 s wait on a stale frame; the
/// top toast says what closed and where, once; text the person typed and did not send is offered
/// back (Copy Text); the keyboard goes. A Mac that only went away (asleep) closes nothing.
final class ClosedUnderYouUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Typing in a terminal (keyboard up, text in the composer) when the Mac closes its tab: the
    /// page moves to the next tab within a few seconds, the keyboard goes, and the toast says
    /// "“server” was closed on Mac Studio" with Copy Text for what was typed.
    @MainActor func testTerminalTabClosedWhileTypingLandsAtOnceAndKeepsTheText() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-terminal-typing", dark: dark)
            let field = app.textViews["terminal.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(mode): the terminal page opened\n\(app.debugDescription)")
            XCTAssertEqual(selectedTab(app), "t-strip-solo", "\(mode): it opened on “server”")
            field.tap()
            field.typeText("npm run deploy")
            attach(app, "typing-\(mode)-1-typing")
            let notice = closeNotice(app)
            XCTAssertTrue(notice.waitForExistence(timeout: 8), "\(mode): the close is said at once, not after a 10 s hold")
            XCTAssertTrue(text(app, "“server” was closed on Mac Studio").exists, "\(mode): what closed, and where\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["closed.notice.copy"].exists, "\(mode): the unsent text is offered back")
            XCTAssertEqual(selectedTab(app), "t-strip-tests", "\(mode): the page went to the next tab, as the Mac's close does")
            XCTAssertFalse(chipExists(app, "t-strip-solo"), "\(mode): the closed tab left the strip")
            waitForKeyboard(app, shown: false, "\(mode): the keyboard went with the closed page")
            attach(app, "typing-\(mode)-2-landed")
            app.buttons["closed.notice.copy"].tap()
            XCTAssertTrue(waitGone(notice, 4), "\(mode): Copy Text takes the notice away")
            attach(app, "typing-\(mode)-3-copied")
            app.terminate()
        }
    }

    /// An agent chat showing an approval when the Mac closes its tab: the chat goes at once (no
    /// 10 s wait, no "closed" card) to the tab beside it, and the toast says so.
    @MainActor func testChatTabClosedWithApprovalShowingLandsAtOnce() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-chat-approval", dark: dark)
            let page = app.descendants(matching: .any)["workspace.ws-cmux"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 30), "\(mode): the cmux workspace opened\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(10) { self.selectedTab(app) == "t-claude" }, "\(mode): it opened on the Claude chat")
            attach(app, "chat-\(mode)-1-approval")
            XCTAssertTrue(closeNotice(app).waitForExistence(timeout: 10), "\(mode): the close is said at once")
            XCTAssertTrue(text(app, "“Claude” was closed on Mac Studio").exists, "\(mode): what closed\n\(app.debugDescription)")
            XCTAssertNotEqual(selectedTab(app), "t-claude", "\(mode): the page left the closed chat")
            XCTAssertFalse(chipExists(app, "t-claude"), "\(mode): the closed chat left the strip")
            XCTAssertFalse(app.staticTexts["Tab closed"].exists, "\(mode): no closed card")
            attach(app, "chat-\(mode)-2-landed")
            app.terminate()
        }
    }

    /// The Mac closes the workspace while the person is in one of its tabs: back to Workspaces at
    /// once (never a blank page), the list says "“strip” was closed on Mac Studio", and the row
    /// leaves the list.
    @MainActor func testWorkspaceClosedFromInsideATabGoesBackToWorkspaces() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-workspace-tab", dark: dark)
            let page = app.descendants(matching: .any)["workspace.ws-strip"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 30), "\(mode): the strip workspace opened\n\(app.debugDescription)")
            attach(app, "workspace-\(mode)-1-open")
            XCTAssertTrue(waitGone(page, 12), "\(mode): the closed workspace's page went back")
            let notice = closeNotice(app)
            XCTAssertTrue(notice.waitForExistence(timeout: 3), "\(mode): the list says what closed\n\(app.debugDescription)")
            XCTAssertTrue(text(app, "“strip” was closed on Mac Studio").exists, "\(mode): in its words")
            attach(app, "workspace-\(mode)-2-back")
            XCTAssertTrue(waitGone(app.buttons["workspace.row.ws-strip"], 5), "\(mode): its row left the list")
            attach(app, "workspace-\(mode)-3-row-gone")
            app.terminate()
        }
    }

    /// The Mac closes the workspace's only tab, and with it the workspace (one commit): back to
    /// Workspaces, with the notice; no new tab is opened on the Mac to fill the empty page.
    @MainActor func testLastTabClosingTakesItsWorkspaceBack() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-last-tab", dark: dark)
            let page = app.descendants(matching: .any)["workspace.ws-design"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 30), "\(mode): the design workspace opened\n\(app.debugDescription)")
            attach(app, "last-tab-\(mode)-1-open")
            XCTAssertTrue(waitGone(page, 12), "\(mode): back to Workspaces")
            XCTAssertTrue(closeNotice(app).waitForExistence(timeout: 3), "\(mode): the list says what closed")
            XCTAssertTrue(text(app, "“design system” was closed on Mac Studio").exists, "\(mode): the workspace, by name\n\(app.debugDescription)")
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Opening a")).firstMatch.exists,
                           "\(mode): no new tab was opened to fill it")
            attach(app, "last-tab-\(mode)-2-back")
            app.terminate()
        }
    }

    /// A Mac that keeps the emptied workspace (an older Mac): the last tab closing still goes
    /// back to Workspaces, saying which tab closed; the workspace's row stays (it is still there).
    @MainActor func testLastTabClosingOnAMacThatKeepsTheWorkspaceGoesBack() {
        let app = launch("closed-last-tab-empty", dark: false)
        let page = app.descendants(matching: .any)["workspace.ws-design"].firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 30), "the design workspace opened\n\(app.debugDescription)")
        XCTAssertTrue(waitGone(page, 12), "back to Workspaces, not an empty page")
        XCTAssertTrue(text(app, "“zsh” was closed on Mac Studio").waitForExistence(timeout: 3), "the tab, by name\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["workspace.row.ws-design"].exists, "the kept workspace stays listed")
        attach(app, "last-tab-kept-1-back")
        app.terminate()
    }

    /// The tab closes while the app is in the background: on return the page already shows the
    /// tab it landed on (no replayed motion), and the notice with the unsent text is still there.
    @MainActor func testClosedWhileInTheBackgroundShowsTheLandingOnReturn() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("closed-background", dark: dark)
            let field = app.textViews["terminal.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 30), "\(mode): the terminal page opened\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(10) { (field.value as? String ?? "").contains("git push") }, "\(mode): the draft is in the composer")
            attach(app, "background-\(mode)-1-draft")
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 6)
            app.activate()
            XCTAssertTrue(closeNotice(app).waitForExistence(timeout: 5), "\(mode): the notice waits for the person\n\(app.debugDescription)")
            XCTAssertTrue(text(app, "“server” was closed on Mac Studio").exists, "\(mode): what closed")
            XCTAssertTrue(app.buttons["closed.notice.copy"].exists, "\(mode): with the unsent text")
            XCTAssertEqual(selectedTab(app), "t-strip-tests", "\(mode): already on the tab it landed on")
            attach(app, "background-\(mode)-2-returned")
            // A notice that holds unsent text stays until the person acts on it.
            Thread.sleep(forTimeInterval: 13)
            XCTAssertTrue(closeNotice(app).exists, "\(mode): the unsent text is not dropped on a timer")
            app.terminate()
        }
    }

    /// Not a close: the Mac goes to sleep, a list without the tab comes while it is away, and it
    /// comes back with the tab. Nothing moves and nothing is said (it passes on the base too:
    /// a guard that the fix does not take a disconnect for a close).
    @MainActor func testDisconnectIsNotAClose() {
        let app = launch("closed-disconnect", dark: false)
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the terminal page opened\n\(app.debugDescription)")
        XCTAssertEqual(selectedTab(app), "t-strip-solo")
        // The demo's Mac goes away 4 s in, stays away 15 s with the tab missing, then comes back.
        for second in 0..<24 {
            XCTAssertFalse(closeNotice(app).exists, "\(second) s: a Mac that went away closed nothing")
            XCTAssertEqual(selectedTab(app), "t-strip-solo", "\(second) s: the page stays on its tab while the Mac is away")
            if second % 8 == 6 { attach(app, "disconnect-\(second)s") }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(chipExists(app, "t-strip-solo"), "the tab is still listed after the Mac came back")
        app.terminate()
    }

    // MARK: Helpers

    @MainActor private func launch(_ demo: String, dark: Bool, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-demo", demo] + extra
        app.launch()
        return app
    }

    private func closeNotice(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["closed.notice"].firstMatch
    }

    /// A line on screen: a static text, or the toast that combines its lines into one element.
    private func text(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// The strip's selected chip's tab id.
    private func selectedTab(_ app: XCUIApplication) -> String? {
        chips(app).first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    private func chipExists(_ app: XCUIApplication, _ id: String) -> Bool {
        chips(app).contains { $0.identifier == "tabs.strip.chip.\(id)" }
    }

    private func chips(_ app: XCUIApplication) -> [XCUIElementSnapshot] {
        guard let root = try? app.descendants(matching: .any)["tabs.strip"].firstMatch.snapshot() else { return [] }
        var found: [XCUIElementSnapshot] = []
        func walk(_ node: XCUIElementSnapshot) {
            if node.identifier.hasPrefix("tabs.strip.chip.") { found.append(node) }
            node.children.forEach(walk)
        }
        walk(root)
        return found
    }

    private func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return condition()
    }

    private func waitGone(_ element: XCUIElement, _ seconds: TimeInterval) -> Bool {
        waitFor(seconds) { !element.exists }
    }

    private func waitForKeyboard(_ app: XCUIApplication, shown: Bool, _ message: String) {
        XCTAssertTrue(waitFor(3) { (app.keyboards.count > 0) == shown }, message)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
