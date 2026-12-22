import XCTest

/// Aziz, 2026-12-04 19:47 PST, on his phone: "the iOS app lost its top toolbar all of a sudden. just
/// seconds before it the app hung for a bit, then it switched to the Workspaces tab and focused me
/// into one of the workspaces, then when I exited out of it the top toolbar is nonexistent." The
/// Workspaces list was there, under no navigation bar at all: no "Workspaces" title, no Teams or New
/// Workspace button, the rows right under the status bar.
///
/// What opened the workspace was the app, not a tap: a relaunch's restore of the last place
/// (`continueRestore`), a cmux link or notification (`open(target:)`), New Task (`startedTask`), the
/// Feed (`openTerminal`). Each switched the tab and pushed the workspace in code. The workspace page
/// hides the navigation bar; after Back the Workspaces root must show it again, with its title and
/// buttons, however the page got there.
///
/// Every case ends on the root after Back and checks the bar, its title, Teams and New Workspace,
/// and that the list starts under the bar. A frame of each step is attached; with the fleet step's
/// `video` argument the recording shows the same moments (`NAVBAR` lines carry the times).
final class WorkspacesNavBarAfterRouteUITests: XCTestCase {
    override func setUp() {
        // Each case records the root after Back even when an earlier check failed.
        continueAfterFailure = true
    }

    // MARK: Cases

    /// The relaunch Aziz saw: the app comes back to the workspace he had open (the launch restore).
    @MainActor func testRestoreAtLaunchThenBackLight() { restoreAtLaunch("light") }
    @MainActor func testRestoreAtLaunchThenBackDark() { restoreAtLaunch("dark") }

    /// A cmux link (or a tapped notification) to a workspace while the Chief tab shows: the tab
    /// switch and the push in one update, into a Workspaces stack that never showed.
    @MainActor func testLinkFromChiefThenBackLight() { linkFromChief("light") }
    @MainActor func testLinkFromChiefThenBackDark() { linkFromChief("dark") }

    /// A link to another workspace while one is open: the open page goes and the new one is pushed.
    @MainActor
    func testLinkOverAnOpenWorkspaceThenBack() {
        let app = launch("dark", tab: "workspaces")
        let row = app.buttons["workspace.row.ws-web"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "ws-web row\n\(app.debugDescription)")
        row.tap()
        XCTAssertTrue(page(app, "ws-web").waitForExistence(timeout: 15), "ws-web opens")
        shoot(app, "over-open-01-ws-web")
        app.open(URL(string: "cmux://workspace/\(Self.linkID("ws_", 1))")!)
        backAndCheck(app, from: "ws-cmux", "over-open")
    }

    /// The route lands while the main thread is busy for 3 s (`nav-route-stall`): the Chief tab, a stall,
    /// the route, more stall, then one late update.
    @MainActor func testRouteDuringAStallThenBack() { demo("nav-route-stall", "dark") }
    /// The route comes while a row's push still animates (`nav-route-mid-push`).
    @MainActor func testRouteWhileAPushAnimatesThenBack() { demo("nav-route-mid-push", "light") }
    /// The route comes while Back still animates (`nav-route-mid-pop`).
    @MainActor func testRouteWhileAPopAnimatesThenBack() { demo("nav-route-mid-pop", "dark") }
    /// New Task's one workspace opens from another tab (`startedTask`).
    @MainActor func testNewTaskFromChiefThenBack() { demo("nav-route-new-task", "light") }

    /// The relaunch on a busy Mac (500 stress workspaces changing 8 times a second), as Aziz's
    /// account has: the same restore and Back, and the main thread measured from launch to the
    /// workspace page (`NAVHANG` line: every turn it held 100 ms or more).
    @MainActor
    func testRestoreUnderABusyMacThenBack() {
        let pingLog = "/tmp/cmux-navbar-ping-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: pingLog) }
        let json = #"{"rootTab":"workspaces","workspaceID":"ws-cmux","macID":"mac-studio"}"#
        let saved = ["-cmuxMobile.lastOpenLocation", "<" + json.utf8.map { String(format: "%02x", $0) }.joined() + ">",
                     "-devswitch.stress.mockAgents", "on"]
        let started = Date().timeIntervalSince1970
        let app = launch("dark", tab: nil, extra: saved, env: ["CMUX_MOBILE_STRESS_MOCK": "500", "CMUX_MOBILE_STRESS_MOCK_RATE": "8",
                                                            "CMUX_MOBILE_PING_LOG": pingLog, "CMUX_MOBILE_PING_MS": "100"])
        XCTAssertTrue(page(app, "ws-cmux").waitForExistence(timeout: 40), "the restore opens ws-cmux\n\(app.debugDescription)")
        let opened = Date().timeIntervalSince1970
        let holds = readHolds(pingLog, after: started)
        let worst = holds.map { $0.ms }.max() ?? 0
        let summary = "launch-to-page=\(String(format: "%.1f", opened - started))s holds>=100ms=\(holds.count) "
            + "holds>=250ms=\(holds.filter { $0.ms >= 250 }.count) worstMs=\(Int(worst)) heldMs=\(Int(holds.map { $0.ms }.reduce(0, +)))"
        print("NAVHANG restore-busy \(summary)")
        let note = XCTAttachment(string: summary + "\n" + holds.map { "\(String(format: "%.3f", $0.t)) \(Int($0.ms)) ms" }.joined(separator: "\n"))
        note.name = "restore-busy-main-thread"
        note.lifetime = .keepAlways
        add(note)
        backAndCheck(app, from: "ws-cmux", "restore-busy")
    }

    /// The control for the case above: the same busy Mac and launch with nothing to restore, on the
    /// list. Its `NAVHANG` line next to the restore's says whether the restore itself holds the main thread.
    @MainActor
    func testBusyLaunchWithoutRestoreControl() {
        let pingLog = "/tmp/cmux-navbar-ping-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: pingLog) }
        let started = Date().timeIntervalSince1970
        let app = launch("dark", tab: "workspaces", extra: ["-devswitch.stress.mockAgents", "on"],
                         env: ["CMUX_MOBILE_STRESS_MOCK": "500", "CMUX_MOBILE_STRESS_MOCK_RATE": "8",
                               "CMUX_MOBILE_PING_LOG": pingLog, "CMUX_MOBILE_PING_MS": "100"])
        XCTAssertTrue(app.collectionViews["workspaces.list"].waitForExistence(timeout: 40), "the list\n\(app.debugDescription)")
        let shown = Date().timeIntervalSince1970
        // As long as the restore case's launch took to its page, so both windows hold the same work.
        pause(3)
        let holds = readHolds(pingLog, after: started)
        let summary = "launch-to-list=\(String(format: "%.1f", shown - started))s holds>=100ms=\(holds.count) "
            + "holds>=250ms=\(holds.filter { $0.ms >= 250 }.count) worstMs=\(Int(holds.map { $0.ms }.max() ?? 0)) "
            + "heldMs=\(Int(holds.map { $0.ms }.reduce(0, +)))"
        print("NAVHANG busy-no-restore \(summary)")
        let note = XCTAttachment(string: summary + "\n" + holds.map { "\(String(format: "%.3f", $0.t)) \(Int($0.ms)) ms" }.joined(separator: "\n"))
        note.name = "busy-no-restore-main-thread"
        note.lifetime = .keepAlways
        add(note)
        assertRootBar(app, "busy-no-restore-root")
    }

    /// A notification about the main Chief (`open(target: .chief)`, `nav-route-chief`) from the
    /// Workspaces tab: it switches to the Chief tab and lands on its root, the main Chief's
    /// conversation with the tab bar, pushing nothing; back on Workspaces, its bar is as it was.
    @MainActor
    func testChiefRouteFromWorkspacesLandsOnTheChiefRoot() {
        let app = launch("light", tab: "workspaces", extra: ["-cmux-mobile-demo", "nav-route-chief"])
        let chiefTab = app.tabBars.buttons["Chief"]
        let selected = expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: chiefTab)
        wait(for: [selected], timeout: 30)
        pause(1.2)
        shoot(app, "chief-route-01-chief-root")
        XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.waitForExistence(timeout: 10),
                      "the notification lands in the main Chief's conversation\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["chief.teams"].firstMatch.exists, "the Chief tab's root (its Teams button), nothing pushed over it")
        XCTAssertTrue(app.tabBars.firstMatch.exists, "the root keeps the tab bar")
        app.tabBars.buttons["Workspaces"].tap()
        assertRootBar(app, "chief-route-02-workspaces-root")
    }

    /// The person's own tap and Back: the bar was always right here (the control).
    @MainActor
    func testRowTapThenBack() {
        let app = launch("light", tab: "workspaces")
        assertRootBar(app, "tap-00-root")
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "ws-cmux row\n\(app.debugDescription)")
        row.tap()
        backAndCheck(app, from: "ws-cmux", "tap")
    }

    // MARK: Leaving by a swipe (how most people go back)

    /// The launch restore, then the system edge swipe back.
    @MainActor func testRestoreThenEdgeSwipeBackDark() { restoreAtLaunch("dark", way: .edgeSwipe) }
    /// The launch restore, a cancelled edge swipe, then Back.
    @MainActor func testRestoreThenCancelledSwipeThenBackDark() { restoreAtLaunch("dark", way: .cancelledSwipeThenButton) }

    /// A link from the Chief tab, then the edge swipe back.
    @MainActor
    func testLinkFromChiefThenEdgeSwipeBackLight() { linkFromChief("light", way: .edgeSwipe) }

    /// The person's own tap, then each swipe: the control for the swipes.
    @MainActor
    func testRowTapThenEdgeSwipeBack() { rowTap("dark", way: .edgeSwipe) }
    @MainActor
    func testRowTapThenCancelledSwipeThenBack() { rowTap("light", way: .cancelledSwipeThenButton) }

    /// A page's push cut short by code emptying the path (`nav-route-pop-mid-push`), then a route.
    @MainActor func testPathEmptiedDuringAPushThenRouteThenBack() { demo("nav-route-pop-mid-push", "dark") }

    /// The relaunch on a busy Mac, left at once with the edge swipe while the main thread is still
    /// busy (Aziz's "hung for a bit", then out of the workspace).
    @MainActor
    func testRestoreUnderABusyMacThenEdgeSwipeAtOnce() {
        let json = #"{"rootTab":"workspaces","workspaceID":"ws-cmux","macID":"mac-studio"}"#
        let saved = ["-cmuxMobile.lastOpenLocation", "<" + json.utf8.map { String(format: "%02x", $0) }.joined() + ">",
                     "-devswitch.stress.mockAgents", "on"]
        let app = launch("light", tab: nil, extra: saved, env: ["CMUX_MOBILE_STRESS_MOCK": "500", "CMUX_MOBILE_STRESS_MOCK_RATE": "8"])
        backAndCheck(app, from: "ws-cmux", "restore-busy-swipe-at-once-light", pageTimeout: 40, way: .edgeSwipe, settle: false)
    }

    /// The Workspaces stack emptied while another tab shows, then back on Workspaces: its bar.
    @MainActor
    func testStackEmptiedOffScreenKeepsTheBar() {
        let app = launch("dark", tab: "chief", extra: ["-cmux-mobile-demo", "nav-route-offscreen-pop"])
        let list = app.collectionViews["workspaces.list"]
        // The list shows first, then ws-web over it, then the Chief tab; wait for the end of the script.
        pause(7)
        XCTAssertTrue(list.waitForExistence(timeout: 20), "back on the list\n\(app.debugDescription)")
        pause(1.0)
        assertRootBar(app, "offscreen-pop-dark-02-root")
        pause(1.5)
        assertRootBar(app, "offscreen-pop-dark-03-root-settled")
    }

    /// `ws-web` open, the Chief tab, then a link to `ws-cmux`: the page replaced while its tab was off screen.
    @MainActor func testLinkReplacesAnOffScreenWorkspaceThenBack() { demo("nav-route-offscreen-replace", "light") }

    /// `ws-web` open, a Chief notification over it, Chief closed, then Workspaces again and Back.
    @MainActor
    func testChiefOverAnOpenWorkspaceThenBack() {
        let app = launch("light", tab: "chief", extra: ["-cmux-mobile-demo", "nav-route-chief-over-workspace"])
        pause(6)
        backAndCheck(app, from: "ws-web", "chief-over-workspace-light", pageTimeout: 30)
    }

    /// A link from the Chief tab and the edge swipe at once, while the push still runs.
    @MainActor
    func testLinkFromChiefThenEdgeSwipeDuringThePushDark() {
        let app = launch("dark", tab: "chief")
        XCTAssertTrue(chiefRoot(app).waitForExistence(timeout: 15), "the Chief tab\n\(app.debugDescription)")
        app.open(URL(string: "cmux://workspace/\(Self.linkID("ws_", 1))")!)
        backAndCheck(app, from: "ws-cmux", "link-chief-swipe-mid-push-dark", way: .edgeSwipe, settle: false)
    }

    // MARK: Steps

    @MainActor
    private func rowTap(_ look: String, way: Leave) {
        let app = launch(look, tab: "workspaces")
        assertRootBar(app, "tap-\(way.rawValue)-00-root")
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "ws-cmux row\n\(app.debugDescription)")
        row.tap()
        backAndCheck(app, from: "ws-cmux", "tap-\(way.rawValue)-\(look)", way: way)
    }

    @MainActor
    private func restoreAtLaunch(_ look: String, way: Leave = .button) {
        // The saved place as the app writes it (JSON data), read before anything this launch saves.
        let json = #"{"rootTab":"workspaces","workspaceID":"ws-cmux","macID":"mac-studio"}"#
        let saved = ["-cmuxMobile.lastOpenLocation", "<" + json.utf8.map { String(format: "%02x", $0) }.joined() + ">"]
        let app = launch(look, tab: nil, extra: saved)
        backAndCheck(app, from: "ws-cmux", way == .button ? "restore-\(look)" : "restore-\(way.rawValue)-\(look)", way: way)
    }

    @MainActor
    private func linkFromChief(_ look: String, way: Leave = .button) {
        let app = launch(look, tab: "chief")
        XCTAssertTrue(chiefRoot(app).waitForExistence(timeout: 15), "the Chief tab\n\(app.debugDescription)")
        shoot(app, "link-chief-\(look)-00-chief")
        app.open(URL(string: "cmux://workspace/\(Self.linkID("ws_", 1))")!)
        backAndCheck(app, from: "ws-cmux", way == .button ? "link-chief-\(look)" : "link-chief-\(way.rawValue)-\(look)", way: way)
    }

    /// The Chief tab's root (the main Chief's conversation; it has no system navigation bar).
    @MainActor
    private func chiefRoot(_ app: XCUIApplication) -> XCUIElement {
        app.textViews["conversation.composer.text"].firstMatch
    }

    @MainActor
    private func demo(_ name: String, _ look: String) {
        let app = launch(look, tab: "chief", extra: ["-cmux-mobile-demo", name])
        backAndCheck(app, from: "ws-cmux", "\(name)-\(look)", pageTimeout: 40)
    }

    /// How the person leaves the workspace page.
    enum Leave: String {
        /// The page's own Back control.
        case button
        /// The system back swipe from the screen's left edge (x = 1 pt), let go past the middle.
        case edgeSwipe
        /// An edge swipe let go a quarter of the way (it cancels: the page stays), then Back.
        case cancelledSwipeThenButton
    }

    /// Waits for the workspace page, leaves it (`way`), and checks the root.
    @MainActor
    private func backAndCheck(_ app: XCUIApplication, from id: String, _ step: String, pageTimeout: TimeInterval = 30,
                              way: Leave = .button, settle: Bool = true) {
        let shown = page(app, id)
        XCTAssertTrue(shown.waitForExistence(timeout: pageTimeout), "\(step): workspace \(id) opens\n\(app.debugDescription)")
        // Its own page, the bar hidden by the page (TabsKit draws the workspace's chrome). With
        // `settle` false the person leaves at once, while the push may still run.
        if settle {
            pause(1.2)
            shoot(app, "\(step)-01-workspace")
        }
        mark(step, "back-\(way.rawValue)")
        switch way {
        case .button:
            tapBack(app, step)
        case .edgeSwipe:
            swipeBack(app, from: 0.0025, to: 0.9)
        case .cancelledSwipeThenButton:
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.0025, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)),
                        withVelocity: .slow, thenHoldForDuration: 0.4)
            pause(1.0)
            shoot(app, "\(step)-01b-after-cancelled-swipe")
            XCTAssertTrue(shown.exists, "\(step): a cancelled swipe stays on the workspace")
            tapBack(app, step)
        }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "\(step): back on the list\n\(app.debugDescription)")
        pause(1.0)
        assertRootBar(app, "\(step)-02-root-after-back")
        // Still there a moment later (nothing hides it again once the pop settles).
        pause(1.5)
        assertRootBar(app, "\(step)-03-root-settled")
    }

    /// The Workspaces root's navigation bar: present, under the status bar, with its title, Teams
    /// the New Workspace compose button over the list, and the list starting under the bar.
    @MainActor
    private func assertRootBar(_ app: XCUIApplication, _ step: String) {
        let bar = app.navigationBars["Workspaces"]
        let exists = bar.waitForExistence(timeout: 3)
        shoot(app, step)
        let frame = exists ? bar.frame : .zero
        let teams = bar.buttons["Teams"]
        let new = app.buttons["workspaces.new"].firstMatch
        let title = bar.staticTexts["Workspaces"]
        let list = app.collectionViews["workspaces.list"]
        print("NAVBAR step=\(step) bar=\(exists) frame=\(Int(frame.minY)),\(Int(frame.height)) title=\(title.exists) teams=\(teams.exists && teams.isHittable) "
              + "new=\(new.exists && new.isHittable) listTop=\(list.exists ? String(format: "%.0f", list.frame.minY) : "-") "
              + "t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        XCTAssertTrue(exists, "\(step): the Workspaces navigation bar is gone (hidden after Back)\n\(app.debugDescription)")
        guard exists else { return }
        XCTAssertGreaterThan(frame.height, 30, "\(step): the bar has its height")
        XCTAssertGreaterThan(frame.minY, 20, "\(step): the bar sits under the status bar")
        XCTAssertTrue(title.exists, "\(step): the bar shows its title \"Workspaces\"")
        XCTAssertTrue(teams.exists && teams.isHittable, "\(step): Teams is in the bar and tappable")
        XCTAssertTrue(new.exists && new.isHittable, "\(step): the New Workspace compose button is over the list and tappable")
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ look: String, tab: String?, extra: [String] = [], env: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        // Setup done, so nothing stands between the launch and its restore or demo.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.setupComplete", "YES"]
        if let tab {
            app.launchArguments += ["-cmux-mobile-tab", tab]
            if !extra.contains("-cmux-mobile-demo") { app.launchArguments += ["-cmux-mobile-no-restore"] }
        }
        app.launchArguments += extra
        app.launchArguments += TeamSwitcherLaunch.drawer
        app.launch()
        // Setup is marked done: a page of it would show at once, so the wait for one stays short (it
        // counts in the busy launch's time to the page).
        app.passFirstRunSetup(appearTimeout: 1)
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "the app runs")
        return app
    }

    @MainActor
    private func page(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)["workspace.\(id)"]
    }

    @MainActor
    private func tapBack(_ app: XCUIApplication, _ step: String) {
        let back = backControl(app)
        XCTAssertTrue(back.waitForExistence(timeout: 10), "\(step): the page's Back\n\(app.debugDescription)")
        back.tap()
    }

    /// A rightward drag across the page at mid height, fast and let go at once, as a thumb does.
    @MainActor
    private func swipeBack(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
    }

    /// The workspace page's Back (TabsKit's leading control).
    @MainActor
    private func backControl(_ app: XCUIApplication) -> XCUIElement {
        let workspaces = app.buttons["Workspaces"].firstMatch
        if workspaces.exists, workspaces.isHittable { return workspaces }
        return app.buttons.matching(NSPredicate(format: "label ==[c] 'Back'")).firstMatch
    }

    /// The app's main-queue ping log (`CMUX_MOBILE_PING_LOG`): each turn the main thread held past the threshold.
    private func readHolds(_ path: String, after start: Double) -> [(t: Double, ms: Double)] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
                  let t = object["t"], let ms = object["ms"], t >= start else { return nil }
            return (t: t, ms: ms)
        }
    }

    /// The mock data's Mac-style ids (`AppStore.mockLinkIDs`): workspace n is `ws_` + n in 32 hex digits.
    static func linkID(_ prefix: String, _ number: Int) -> String { prefix + String(format: "%032x", number) }

    @MainActor
    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        print("CMUX_MOBILE_UI_STEP \(name)")
    }

    private func mark(_ flow: String, _ event: String) {
        print("NAVT flow=\(flow) event=\(event) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
