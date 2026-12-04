import XCTest

/// Aziz, 2026-12-04, from his iPhone: "after returning from a chief conversation the tab bar
/// disappears". A Chief conversation also opens from outside the app: a Chief notification or a
/// Home conversation link selects Home and pushes the conversation in one update
/// (``ShellModel/open(target:)``), the case `TabBarVisibility` says SwiftUI's own tab bar hide
/// drops. Each test opens the conversation that way, from each tab and with the app in front
/// or in the background, leaves it (the header's Back or the edge swipe), and checks Home's list
/// has its bar: drawn, reachable, the shell's path and the navigation controller agreeing
/// (the probe's `nav=1 path=0`), and its buttons switching tabs.
final class ChiefTabBarLinkInUITests: XCTestCase {
    /// A Home conversation link (DeepLinkUITests: it opens the Chief conversation on Home).
    private static let chiefLink = URL(string: "cmux://conversation/home/message/m1")!

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testLinkFromEachTabThenBack() {
        let app = launch()
        for (round, from) in ["Home", "Workspaces", "Settings"].enumerated() {
            for leave in ["back", "swipe"] {
                let step = "r\(round + 1)-from-\(from)-\(leave)"
                app.tabBars.buttons[from].tap()
                openInPlace(app, Self.chiefLink)
                expectConversation(app, "\(step)-link-in")
                leaveConversation(app, leave)
                expectRoot(app, step)
            }
        }
    }

    @MainActor
    func testLinkWithAppInBackgroundThenBack() {
        let app = launch()
        for (round, from) in ["Home", "Workspaces"].enumerated() {
            let step = "r\(round + 1)-background-from-\(from)"
            app.tabBars.buttons[from].tap()
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.wait(for: .runningBackgroundSuspended, timeout: 5),
                          "\(step): the app did not go to the background")
            openInPlace(app, Self.chiefLink)
            expectConversation(app, "\(step)-link-in")
            leaveConversation(app, "back")
            expectRoot(app, step)
        }
    }

    @MainActor
    func testLinkOverAnOpenConversationThenBack() {
        let app = launch()
        let row = app.descendants(matching: .any)["home.chief.mac"].firstMatch
        let chief = row.waitForExistence(timeout: 10) ? row : app.descendants(matching: .any)["home.chief"].firstMatch
        XCTAssertTrue(chief.waitForExistence(timeout: 10), "no Chief row on Home")
        chief.tap()
        expectConversation(app, "opened-from-row")
        openInPlace(app, Self.chiefLink)
        expectConversation(app, "link-over-conversation")
        leaveConversation(app, "back")
        expectRoot(app, "back-after-link-over-conversation")
    }

    @MainActor
    func testLinkOverAWorkspaceThenBack() {
        let app = launch()
        app.tabBars.buttons["Workspaces"].tap()
        let workspace = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 10), "no workspace row")
        workspace.tap()
        XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-cmux"].waitForExistence(timeout: 15), "the workspace did not open")
        openInPlace(app, Self.chiefLink)
        expectConversation(app, "link-over-workspace")
        leaveConversation(app, "back")
        expectRoot(app, "back-after-link-over-workspace")
    }

    // MARK: Steps

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "home", "-cmux-mobile-no-restore", "-cmux-mobile-tabbar-probe"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "no tab bar at launch")
        return app
    }

    /// Opens `url` the way another app would, into the running app (`XCUIApplication.open`
    /// ends the app and launches it again with the URL).
    @MainActor
    private func openInPlace(_ app: XCUIApplication, _ url: URL) {
        XCUIDevice.shared.system.open(url)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"].firstMatch
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "back in the app after the link")
    }

    @MainActor
    private func leaveConversation(_ app: XCUIApplication, _ how: String) {
        if how == "swipe" {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        } else {
            let back = app.buttons["Back"].firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 10), "no Back in the conversation header")
            back.tap()
        }
    }

    // MARK: Checks

    @MainActor
    private func probe(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["shell.tabbar.probe"].firstMatch
    }

    @MainActor
    private func expectConversation(_ app: XCUIApplication, _ step: String) {
        XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.waitForExistence(timeout: 15), "\(step): no Chief conversation")
        let probe = probe(app)
        let gone = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "value BEGINSWITH 'gone'"), evaluatedWith: probe)],
                                    timeout: 15) == .completed
        let state = (probe.value as? String) ?? "no probe"
        print("CMUX_CHIEF_TABBAR \(step) pushed: \(gone ? "ok" : "TAB BAR SHOWN") [\(state)]")
        XCTAssertTrue(gone, "\(step): the tab bar is drawn over the conversation [\(state)]")
        attach(app, gone ? step : "FAIL-\(step)")
    }

    /// Home's list with its bar: drawn, reachable, the path and the stack agreeing; then the
    /// Workspaces button shows its list and Home comes back with the bar.
    @MainActor
    private func expectRoot(_ app: XCUIApplication, _ step: String) {
        let probe = probe(app)
        let pattern = "^drawn .* ax=1 touch=1 .* nav=1 path=0$"
        let ok = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "value MATCHES %@", pattern), evaluatedWith: probe)],
                                  timeout: 15) == .completed
            || ((probe.value as? String)?.range(of: pattern, options: .regularExpression)) != nil
        let workspaces = app.tabBars.buttons["Workspaces"]
        let hittable = workspaces.waitForExistence(timeout: 5) && workspaces.isHittable
        let state = (probe.value as? String) ?? "no probe"
        print("CMUX_CHIEF_TABBAR \(step) root: \(ok && hittable ? "ok" : "NO TAB BAR") [\(state)]")
        XCTAssertTrue(ok, "\(step): Home's list without the tab bar, or a stack and path that disagree [\(state)]")
        XCTAssertTrue(hittable, "\(step): the Workspaces tab button is not hittable [\(state)]")
        attach(app, ok && hittable ? step : "FAIL-\(step)")
        guard hittable else { return }
        workspaces.tap()
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 10)
            || app.descendants(matching: .any)["workspace.ws-cmux"].exists, "\(step): Workspaces did not show")
        // A workspace left open on Workspaces (the link-over-workspace test) closes first.
        if app.descendants(matching: .any)["workspace.ws-cmux"].exists, !app.tabBars.firstMatch.isHittable {
            app.buttons["Back"].firstMatch.tap()
        }
        app.tabBars.buttons["Home"].tap()
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
