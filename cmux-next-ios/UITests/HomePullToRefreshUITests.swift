import XCTest

/// The user, 2026-11-23: "the Chiefs list should have swipe to refresh just like the Workspaces
/// list does." Home's pull to refresh: idle, a short pull, a full pull that refreshes, then done,
/// in light and in dark. While it refreshes, its wheel is the only thing that says so: no
/// "Reconnecting…" toast over it (Aziz, 2026-12-04, on his iPhone).
final class HomePullToRefreshUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ demo: String, mode: String = "light", refreshSeconds: Double? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        // The app's own Appearance setting (Settings > Appearance), which overrides the system's.
        app.launchArguments += ["-cmuxMobile.settings.appearance", mode]
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let refreshSeconds { app.launchEnvironment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] = "\(refreshSeconds)" }
        // The refresh ledger: its trace of the wheel's steps goes into every failure message.
        app.launchEnvironment["CMUX_MOBILE_REFRESH_LEDGER"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-demo", demo]
        app.launch()
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 5) { app.buttons.element(boundBy: 0).tap() }
        return app
    }

    private let modes = ["light", "dark"]

    /// Workspaces' pull to refresh on the Chiefs list: idle, a short pull that springs back,
    /// a full pull that refreshes (the rows rest a 60 pt slot lower, under the turning wheel, as
    /// Mail's do: Aziz, 2026-12-05), then done, the rows back where they were.
    @MainActor
    func testPullToRefresh() throws {
        for mode in modes {
            let app = launch("home-pull-refresh", mode: mode, refreshSeconds: 8)
            let first = app.buttons["home.row.stress-4"]
            XCTAssertTrue(first.waitForExistence(timeout: 30), "rows\n\(app.debugDescription)")
            sleep(1)
            attach(app, "ptr-1-idle-\(mode)")
            let top = first.frame.minY
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: top + 20))
            // A short pull: the ticks fill in but it never refreshes, and the list springs back.
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 110)),
                        withVelocity: .slow, thenHoldForDuration: 0.6)
            sleep(1)
            // The pull also opens the search drawer above the list (as on Workspaces), which stays.
            let rest = first.frame.minY
            XCTAssertLessThan(rest - top, 80, "a short pull never refreshes: at most the search drawer opened")
            attach(app, "ptr-1b-after-short-pull-\(mode)")
            // A full pull, top of the list to the bottom of the screen: UIKit's rubber band turns
            // it into the 186 pt that starts a refresh (420 pt of drag gives only about 180 pt).
            fullPull(app)
            // Read the rows and the wheel before any screenshot: on a busy simulator a screenshot
            // takes seconds, and the wheel turns at most 2 s after the lift
            // (`ListPullToRefresh.longestHoldAfterLift`; Aziz, 2026-12-05: "it also gets stuck on
            // spinning every time").
            let refreshingAt = first.frame.minY
            let during = readout(app)
            XCTAssertTrue(during.contains("began=1"), "the full pull did not refresh; \(during)")
            XCTAssertTrue(during.contains("refreshing=true"), "the wheel stopped as the finger lifted; \(during)")
            // The rows rest in the slot under the wheel, never back up under it
            // (Aziz, 2026-12-05: "our pull to refresh spinner overlays over the first list row").
            XCTAssertGreaterThan(refreshingAt - rest, 45,
                                 "the rows sprang back under the wheel (\(refreshingAt), rest \(rest)); \(during)")
            // The pull's wheel is the one thing that says Home is reaching the Mac (Aziz, 2026-12-04:
            // "when pull to refresh is specifcially used we must let it be the mechanism for
            // indicsting connectinv rather then showing a new toast"). The rig's refresh is Home's
            // own retry with a slow read (8 s), so a toast it brings shows within the first 3 s.
            let toast = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Reconnecting")).firstMatch
            let toastShowed = toast.waitForExistence(timeout: 3)
            attach(app, "ptr-2-refreshing-\(mode)")
            XCTAssertFalse(toastShowed, "a pull to refresh showed a Reconnecting toast beside its own wheel")
            // The read is still out (8 s), but the wheel is gone and the slot closed by now.
            // (The ledger's `lastTurnMs` is the wheel's own end; the readout's `refreshing` is the read's.)
            let after = readout(app)
            XCTAssertFalse(after.contains("lastTurnMs=-1"), "the wheel still turned 3 s after the lift; \(after)")
            sleep(10)
            // Done: the slot closed, the rows back under the search field, or at the list's top.
            XCTAssertTrue(abs(first.frame.minY - rest) < 2 || abs(first.frame.minY - top) < 2,
                          "the rows moved when the refresh ended (\(first.frame.minY)); \(readout(app))")
            attach(app, "ptr-3-done-\(mode)")
            app.terminate()
        }
    }

    /// The pull control's own state (DEBUG, with the rig's refresh): attached, furthest pull, refreshes.
    @MainActor
    private func readout(_ app: XCUIApplication) -> String {
        let element = app.descendants(matching: .any)["list.pullToRefresh.readout"]
        let ledger = app.descendants(matching: .any)["refresh.ledger"]
        let trace = ledger.exists ? " ledger: \(ledger.value as? String ?? "?")" : ""
        return (element.exists ? "readout: \(element.value as? String ?? "?")" : "readout: missing (the probe never found the list)") + trace
    }

    /// From the top of the list to the bottom of the screen, slowly, then let go.
    @MainActor
    private func fullPull(_ app: XCUIApplication) {
        // In the list (the pinned grid's gap between tiles), not on the bars: a drag that starts
        // on the toolbar or the search field barely moves the list.
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: 0.25))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: 0.995))
        top.press(forDuration: 0.1, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

/// `ListPullToRefresh.slotHeight`: the room above the rows while a refresh runs.
enum ListSlot {
    static let height: CGFloat = 60
}
