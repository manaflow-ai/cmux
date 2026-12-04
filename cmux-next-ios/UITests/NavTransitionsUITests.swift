import XCTest

/// Every navigation transition of the app, driven one at a time with idle time on both sides, for
/// frame-by-frame review against Apple Reminders (I38, Aziz 2026-12-03: "smooth, graceful, and
/// non-shocking"). Run it with the fleet step's `video` argument: each flow prints
/// `NAVT flow=<id> event=stimulus|end t=<epoch>`, which `ui-video-start.txt` lines up with
/// `ui-video.mp4` to cut one clip per transition.
///
/// It also checks what it can read without the video: a push lands on its screen and a back
/// (button or edge swipe) returns to the list, and a cancelled edge swipe leaves the screen up.
final class NavTransitionsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    // MARK: Workspaces list <-> workspace

    @MainActor
    func testWorkspaceOpenAndBack() { workspaceOpenAndBack(appearance: "dark") }

    /// The same in light mode (the bars' glass and the list's dimming look different there).
    @MainActor
    func testWorkspaceOpenAndBackLight() { workspaceOpenAndBack(appearance: "light", prefix: "light-") }

    @MainActor
    private func workspaceOpenAndBack(appearance: String, prefix: String = "") {
        let app = launch(tab: "workspaces", extra: ["-cmux-mobile-navmorph-probe"], appearance: appearance)
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "ws-cmux row\n\(app.debugDescription)")
        let page = app.descendants(matching: .any)["workspace.ws-cmux"]
        func flow(_ id: String, settle: TimeInterval = 1.8, _ input: () -> Void) { self.flow(prefix + id, settle: settle, input) }

        flow("ws-open-tap") { row.tap() }
        XCTAssertTrue(page.waitForExistence(timeout: 10), "the workspace opens")
        barSidesShown(app, "after the push")
        // The first open is cold (it builds the page and its glass): the app may draw only a frame
        // or two of it, so it may only be `stalled`; the second open below is warm and must morph.
        listBarHandedOff(app, "push", "the push from the list", allowStall: true)
        flow("ws-back-button") { self.back(app).tap() }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Back returns to the list")
        listBarHandedOff(app, "pop", "Back to the list")

        flow("ws-open-tap-2") { row.tap() }
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        barSidesShown(app, "after the second push")
        listBarHandedOff(app, "push", "the second push from the list")
        flow("ws-back-swipe") { self.edgeSwipe(app, to: 0.8) }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "an edge swipe returns to the list")

        flow("ws-open-tap-3") { row.tap() }
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        flow("ws-back-swipe-cancel") { self.edgeSwipe(app, to: 0.25, back: true) }
        XCTAssertTrue(page.exists, "a short swipe that comes back leaves the workspace up")
        barSidesShown(app, "after a cancelled back swipe")
        // A drag down scrolls the terminal or the agent's TUI: it never closes the page.
        flow("ws-drag-down-stays") {
            let window = app.windows.firstMatch
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)),
                       withVelocity: 900, thenHoldForDuration: 0.05)
        }
        XCTAssertTrue(page.exists, "a drag down leaves the workspace up")
        XCTAssertFalse(row.isHittable, "a drag down does not show the list")
        flow("ws-back-swipe-slow") { self.edgeSwipe(app, to: 0.85, velocity: 180) }
        XCTAssertTrue(row.waitForExistence(timeout: 10))
    }

    /// A workspace opened from code (a link, a notification, the launch restore, Open in New
    /// Workspace): ShellModel.show(workspace:), here through the reopen demo.
    @MainActor
    func testWorkspaceOpenedFromCode() {
        let app = launch(tab: nil, extra: ["-cmux-mobile-demo", "workspaces-reopen"])
        flow("ws-open-code", settle: 9.0) {}
        _ = app
    }

    /// New Task: the floating button's composer, opened and cancelled.
    @MainActor
    func testNewTask() {
        let app = launch(tab: "workspaces")
        let button = app.buttons["workspaces.newTask"].firstMatch
        guard button.waitForExistence(timeout: 30) else {
            print("NAVT flow=new-task-open unsupported reason=no New Task button")
            return
        }
        flow("new-task-open") { button.tap() }
        let cancel = app.buttons["taskComposer.cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "the composer opens")
        flow("new-task-cancel") { cancel.tap() }
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Cancel returns to the list")
    }

    // MARK: Workspace grid and tabs

    @MainActor
    func testWorkspaceGridAndTabs() {
        let app = launch(tab: "workspaces")
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-cmux"].waitForExistence(timeout: 10)
        pause(1.5)
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "Tabs button")
        flow("ws-grid-open") { tabs.tap() }
        let cards = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.card.'"))
        let second = cards.element(boundBy: min(1, max(0, cards.count - 1)))
        if second.waitForExistence(timeout: 5) {
            flow("ws-grid-card") { second.tap() }
        } else {
            print("NAVT flow=ws-grid-card unsupported reason=no tab card")
        }
        if tabs.waitForExistence(timeout: 5) {
            flow("ws-grid-open-2") { tabs.tap() }
            flow("ws-grid-close-swipe") { app.swipeDown() }
        }
        // Bottom bar swipe: tab to tab without the grid.
        let bar = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95))
        flow("tab-swipe") {
            bar.press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.95)))
        }
    }

    // MARK: Home

    @MainActor
    func testHomeChiefAndAgent() {
        let app = launch(tab: "home")
        let chief = app.descendants(matching: .any)["home.chief"].firstMatch
        if chief.waitForExistence(timeout: 20) {
            flow("home-chief-open") { chief.tap() }
            flow("home-chief-back-button") { self.navBack(app) }
            if chief.waitForExistence(timeout: 10) {
                flow("home-chief-open-2") { chief.tap() }
                flow("home-chief-back-swipe") { self.edgeSwipe(app, to: 0.8) }
            }
        } else {
            print("NAVT flow=home-chief-open unsupported reason=no home.chief row")
        }
        let agent = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'home.row.'")).firstMatch
        if agent.waitForExistence(timeout: 10) {
            flow("home-agent-open") { agent.tap() }
            flow("home-agent-back-swipe") { self.edgeSwipe(app, to: 0.8) }
        } else {
            print("NAVT flow=home-agent-open unsupported reason=no home.row")
        }
        let compose = app.descendants(matching: .any)["home.compose"].firstMatch
        if compose.waitForExistence(timeout: 10) {
            flow("home-new-message") { compose.tap() }
            flow("home-new-message-close") { self.navBack(app) }
        } else {
            print("NAVT flow=home-new-message unsupported reason=no home.compose")
        }
    }

    // MARK: Settings

    @MainActor
    func testSettingsPushAndPop() {
        let app = launch(tab: "settings")
        let terminal = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Terminal'")).firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 20), "Settings › Terminal")
        flow("settings-push") { terminal.tap() }
        flow("settings-pop-button") { self.navBack(app) }
        if terminal.waitForExistence(timeout: 5) {
            flow("settings-push-2") { terminal.tap() }
            flow("settings-pop-swipe") { self.edgeSwipe(app, to: 0.8) }
        }
        let browser = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Browser'")).firstMatch
        if browser.waitForExistence(timeout: 5) {
            flow("settings-push-browser") { browser.tap() }
            flow("settings-pop-browser") { self.navBack(app) }
        }
    }

    // MARK: Sheets

    @MainActor
    func testSheets() {
        let app = launch(tab: "home")
        let cloud = app.buttons["Cloud chats"].firstMatch
        if cloud.waitForExistence(timeout: 20) {
            flow("sheet-cloud-chats") { cloud.tap() }
            flow("sheet-cloud-chats-dismiss") { app.swipeDown(velocity: .fast) }
        } else {
            print("NAVT flow=sheet-cloud-chats unsupported reason=no Cloud chats button")
        }
        let teams = app.buttons["Teams"].firstMatch
        if teams.waitForExistence(timeout: 5) {
            flow("sidebar-open") { teams.tap() }
            flow("sidebar-close") {
                app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            }
        }
    }

    // MARK: Tab bar switches

    @MainActor
    func testRootTabSwitches() {
        let app = launch(tab: "home")
        for name in ["Workspaces", "Settings", "Home"] {
            let button = app.tabBars.buttons[name].firstMatch
            if button.waitForExistence(timeout: 10) {
                flow("root-tab-\(name.lowercased())") { button.tap() }
            }
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(tab: String?, extra: [String] = [], appearance: String = "dark") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", appearance]
        if let tab { app.launchArguments += ["-cmux-mobile-tab", tab] }
        app.launchArguments += extra
        app.launch()
        app.passFirstRunSetup()
        pause(1.5)
        return app
    }

    /// Prints the stimulus, runs the input, waits for it to settle, prints the end.
    @MainActor
    private func flow(_ id: String, settle: TimeInterval = 1.8, _ input: () -> Void) {
        pause(1.0)
        print("NAVT flow=\(id) event=stimulus t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        input()
        pause(settle)
        print("NAVT flow=\(id) event=end t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    /// The list's bar handed its glass to the morph while the page moved (I38, the 937676da
    /// recording: the list's bar stayed fully up over the morph for the whole push, then went at
    /// once with Back and Tabs popping in after it). The app keeps the last push or pop frame by
    /// frame (`workspaces.navmorph.probe`, WorkspaceNavMorphTrace): the morph followed the page
    /// over several frames, and on none where its glass was solid was the list's bar still drawn.
    @MainActor
    private func listBarHandedOff(_ app: XCUIApplication, _ kind: String, _ when: String, allowStall: Bool = false) {
        let probe = app.descendants(matching: .any)["workspaces.navmorph.probe"].firstMatch
        XCTAssertTrue(probe.waitForExistence(timeout: 3), "the nav morph probe is installed")
        let value = probe.value as? String ?? ""
        print("NAVT morph \(kind): \(value)")
        let attachment = XCTAttachment(string: value)
        attachment.name = "navmorph-\(kind)-\(when)"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(value.hasPrefix("\(kind) done"), "\(when): the morph followed it (\(value))")
        let handedOff = value.contains("handoff=ok") || (allowStall && value.contains("handoff=stalled"))
        XCTAssertTrue(handedOff, "\(when): the list's bar faded under the morph while the page moved (\(value))")
    }

    /// The workspace's own Back and Tabs circles are on screen and take taps: the bar morph
    /// (WorkspaceNavMorph) draws them only while the push or pop moves the page, and hands them
    /// back to the page when it settles or the back swipe is cancelled.
    @MainActor
    private func barSidesShown(_ app: XCUIApplication, _ when: String) {
        let back = app.buttons.matching(NSPredicate(format: "label ==[c] 'Back'")).firstMatch
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 3) && back.isHittable, "the workspace's Back is shown \(when)")
        XCTAssertTrue(tabs.waitForExistence(timeout: 3) && tabs.isHittable, "the workspace's Tabs is shown \(when)")
    }

    /// The workspace's own Back (TabsKit's bottom-leading chevron, or the grid header's).
    @MainActor
    private func back(_ app: XCUIApplication) -> XCUIElement {
        let workspaces = app.buttons["Workspaces"].firstMatch
        if workspaces.exists, workspaces.isHittable { return workspaces }
        return app.buttons.matching(NSPredicate(format: "label ==[c] 'Back'")).firstMatch
    }

    /// The navigation bar's back button, or a Close/Cancel/Done.
    @MainActor
    private func navBack(_ app: XCUIApplication) {
        let bar = app.navigationBars.buttons.element(boundBy: 0)
        if bar.exists, bar.isHittable { bar.tap(); return }
        for label in ["Back", "Close", "Cancel", "Done"] {
            let b = app.buttons.matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch
            if b.exists, b.isHittable { b.tap(); return }
        }
        edgeSwipe(app, to: 0.8)
    }

    /// An interactive back swipe from the left edge, held so the transition tracks the finger.
    @MainActor
    private func edgeSwipe(_ app: XCUIApplication, to x: CGFloat, velocity: XCUIGestureVelocity = 400, back: Bool = false) {
        let window = app.windows.firstMatch
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5))
        if back {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0.3)
            // XCUITest cannot reverse a drag mid-gesture: a short, slow one that ends under a third
            // of the width is the cancel (UIKit rolls it back).
            return
        }
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0.05)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
