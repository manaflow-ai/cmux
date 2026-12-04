import XCTest

/// Aziz, 2026-12-04, from his iPhone: "after returning from a chief conversation the tab bar
/// disappears" (Home's Chief list with no bar under it). Opens the Chief conversation from its
/// Home row and leaves it every way a person does, against mock data:
///
/// - the header's Back button, with and without the keyboard up,
/// - the system edge swipe back,
/// - an edge swipe let go early (the pop cancels: still the conversation, no bar), then Back,
/// - Chief's info pushed over the conversation and swiped away (no bar), then Back,
/// - a link out to a workspace while the conversation is up, back to the Workspaces list,
///   Home again (the conversation, no bar), then Back.
///
/// While the conversation is up the bar is gone; back on Home's list it is drawn, VoiceOver and
/// touches reach it, and its buttons switch tabs. Each check prints a `CMUX_CHIEF_TABBAR` line
/// and attaches the screen.
final class ChiefTabBarReturnUITests: XCTestCase {
    /// How long a check waits for the bar to settle. On the broken build it never comes back.
    private static let settle: TimeInterval = 20

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testBackButtonReturnsTheTabBar() {
        let app = launch()
        expectRoot(app, "launch")
        for round in 1...3 {
            openChief(app, "r\(round)-open")
            tapBack(app)
            expectRoot(app, "r\(round)-back-button")
            switchTabsAndReturn(app, "r\(round)-back-button")
        }
    }

    @MainActor
    func testEdgeSwipeReturnsTheTabBar() {
        let app = launch()
        expectRoot(app, "launch")
        for round in 1...3 {
            openChief(app, "r\(round)-open")
            edgeSwipe(app, commit: true)
            expectRoot(app, "r\(round)-edge-swipe")
            switchTabsAndReturn(app, "r\(round)-edge-swipe")
        }
    }

    @MainActor
    func testCancelledSwipeKeepsItHiddenThenBackReturnsIt() {
        let app = launch()
        for round in 1...2 {
            openChief(app, "r\(round)-open")
            edgeSwipe(app, commit: false)
            XCTAssertTrue(composer(app).waitForExistence(timeout: 10), "r\(round): the cancelled swipe left the conversation")
            expectBarGone(app, "r\(round)-cancelled-swipe")
            tapBack(app)
            expectRoot(app, "r\(round)-back-after-cancel")
            switchTabsAndReturn(app, "r\(round)-back-after-cancel")
        }
    }

    @MainActor
    func testKeyboardAndInfoPageThenBack() {
        let app = launch()
        for round in 1...2 {
            openChief(app, "r\(round)-open")
            let field = composer(app)
            field.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 5) {
                field.typeText("hi")
                expectBarGone(app, "r\(round)-keyboard-up")
            } else {
                print("CMUX_CHIEF_TABBAR r\(round)-keyboard: SKIPPED (no keyboard)")
            }
            tapBack(app)
            expectRoot(app, "r\(round)-back-with-keyboard")
            switchTabsAndReturn(app, "r\(round)-back-with-keyboard")

            openChief(app, "r\(round)-open-for-info")
            let info = app.buttons["Chief"].firstMatch
            if info.waitForExistence(timeout: 5), info.isHittable {
                info.tap()
                expectBarGone(app, "r\(round)-info")
                edgeSwipe(app, commit: true)
                XCTAssertTrue(composer(app).waitForExistence(timeout: 10), "r\(round): not back on the conversation from its info")
                expectBarGone(app, "r\(round)-info-back")
            } else {
                print("CMUX_CHIEF_TABBAR r\(round)-info: SKIPPED (no Chief button in the header)")
            }
            tapBack(app)
            expectRoot(app, "r\(round)-back-after-info")
            switchTabsAndReturn(app, "r\(round)-back-after-info")
        }
    }

    @MainActor
    func testLinkOutThenHomeThenBack() {
        let app = launch()
        for round in 1...2 {
            openChief(app, "r\(round)-open")
            // A workspace link while the conversation is up (mock link ids, `AppStore.mockLinkIDs`:
            // workspace 2 is ws-web): Workspaces, its workspace pushed; Home keeps its stack.
            openInPlace(app, URL(string: "cmux-dev://workspace/ws_" + String(format: "%032x", 2))!)
            XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-web"].waitForExistence(timeout: 15), "r\(round): link out")
            expectBarGone(app, "r\(round)-link-out")
            leaveWorkspace(app)
            expectRoot(app, "r\(round)-workspaces-list")
            // Home again: its conversation is still up, so no bar.
            app.tabBars.buttons["Home"].tap()
            XCTAssertTrue(composer(app).waitForExistence(timeout: 10), "r\(round): Home lost its conversation")
            expectBarGone(app, "r\(round)-home-conversation-again")
            tapBack(app)
            expectRoot(app, "r\(round)-back-after-link")
            switchTabsAndReturn(app, "r\(round)-back-after-link")
        }
    }

    // MARK: Steps

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "home", "-cmux-mobile-no-restore", "-cmux-mobile-tabbar-probe"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// Home's Chief row: the Mac's Chief (a row or a pinned tile), else the Cloud Chief.
    @MainActor
    private func chiefRow(_ app: XCUIApplication) -> XCUIElement {
        let any = app.descendants(matching: .any)
        for id in ["home.chief.mac", "home.chief"] where any[id].firstMatch.waitForExistence(timeout: 5) {
            return any[id].firstMatch
        }
        return any.matching(NSPredicate(format: "identifier BEGINSWITH 'home.row.conv_chief'")).firstMatch
    }

    @MainActor
    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.textViews["conversation.composer.text"].firstMatch
    }

    @MainActor
    private func openChief(_ app: XCUIApplication, _ step: String) {
        let row = chiefRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(step): no Chief row on Home\n\(app.debugDescription)")
        row.tap()
        XCTAssertTrue(composer(app).waitForExistence(timeout: 15), "\(step): the conversation did not open")
        expectBarGone(app, step)
    }

    /// The conversation header's own Back (the navigation bar is hidden there).
    @MainActor
    private func tapBack(_ app: XCUIApplication) {
        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10), "no Back in the conversation header")
        back.tap()
    }

    /// The system edge swipe back. `commit: false` lets go a quarter of the way, slowly: the pop cancels.
    @MainActor
    private func edgeSwipe(_ app: XCUIApplication, commit: Bool) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: commit ? 0.9 : 0.25, dy: 0.45))
        if commit {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        } else {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        }
    }

    /// Opens `url` the way another app would, into the running app (`XCUIApplication.open`
    /// ends the app and launches it again with the URL, so Home's stack would be gone).
    @MainActor
    private func openInPlace(_ app: XCUIApplication, _ url: URL) {
        XCUIDevice.shared.system.open(url)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"].firstMatch
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "back in the app after the link")
    }

    /// Off a workspace page: the edge swipe, else its Back.
    @MainActor
    private func leaveWorkspace(_ app: XCUIApplication) {
        edgeSwipe(app, commit: true)
        if app.tabBars.firstMatch.waitForExistence(timeout: 3) { return }
        let back = app.buttons["Back"].firstMatch
        if back.exists, back.isEnabled { back.tap() }
    }

    /// The bar's buttons do their job: Workspaces shows its list, Home shows Home's list with the bar.
    @MainActor
    private func switchTabsAndReturn(_ app: XCUIApplication, _ step: String) {
        let workspaces = app.tabBars.buttons["Workspaces"]
        guard workspaces.exists, workspaces.isHittable else {
            XCTFail("\(step): no Workspaces tab button to switch with")
            return
        }
        workspaces.tap()
        let list = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "\(step): Workspaces did not show its list")
        expectRoot(app, "\(step)-switched-to-workspaces")
        app.tabBars.buttons["Home"].tap()
        XCTAssertTrue(chiefRow(app).waitForExistence(timeout: 10), "\(step): Home did not show its list")
        expectRoot(app, "\(step)-switched-back-home")
    }

    // MARK: Checks

    /// The probe (`TabBarProbe`): the real UITabBar's state, not the accessibility tree's.
    @MainActor
    private func probe(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["shell.tabbar.probe"].firstMatch
    }

    /// A tab root: the bar is drawn, VoiceOver and touches reach it, and its Workspaces button is hittable.
    @MainActor
    private func expectRoot(_ app: XCUIApplication, _ step: String) {
        let probe = probe(app)
        let pattern = "^drawn .* ax=1 touch=1 .*"
        let drawn = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "value MATCHES %@", pattern), evaluatedWith: probe)],
                                     timeout: Self.settle) == .completed
            || ((probe.value as? String)?.range(of: pattern, options: .regularExpression)) != nil
        let button = app.tabBars.buttons["Workspaces"]
        let hittable = button.waitForExistence(timeout: 5) && button.isHittable
        let state = (probe.value as? String) ?? "no probe"
        let ok = drawn && hittable
        print("CMUX_CHIEF_TABBAR \(step) root: \(ok ? "ok" : "NO TAB BAR") [\(state)]")
        XCTAssertTrue(drawn, "\(step): the tab bar is not drawn on Home's list [\(state)]")
        XCTAssertTrue(hittable, "\(step): the Workspaces tab button is not hittable [\(state)]")
        attach(app, ok ? step : "FAIL-\(step)")
    }

    /// A pushed screen: the bar is not drawn and VoiceOver cannot reach it.
    @MainActor
    private func expectBarGone(_ app: XCUIApplication, _ step: String) {
        let probe = probe(app)
        let gone = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "value BEGINSWITH 'gone'"), evaluatedWith: probe)],
                                    timeout: Self.settle) == .completed
            || ((probe.value as? String)?.hasPrefix("gone") ?? false)
        let axGone = XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.tabBars.firstMatch)],
                                      timeout: 5) == .completed || !app.tabBars.firstMatch.exists
        let state = (probe.value as? String) ?? "no probe"
        print("CMUX_CHIEF_TABBAR \(step) pushed: \(gone && axGone ? "ok" : "TAB BAR SHOWN") [\(state)]")
        XCTAssertTrue(gone, "\(step): the tab bar is drawn over the conversation [\(state)]")
        XCTAssertTrue(axGone, "\(step): VoiceOver reaches the tab bar over the conversation")
        attach(app, gone && axGone ? step : "FAIL-\(step)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
