import XCTest

/// The user, 2026-11-23: "the Chiefs list should have swipe to refresh just like the Workspaces
/// list does." Home's pull to refresh: idle, a short pull, a full pull that refreshes, then done,
/// in light and in dark. While it refreshes, its wheel is the only thing that says so: no
/// "Reconnecting…" toast over it (Aziz, 2026-12-04, on his iPhone). The wheel goes 2 s after the lift at
/// the latest (`ListPullToRefresh.longestHoldAfterLift`); a read still out then speaks in Home's toast
/// exactly as a read with no pull does: "Reconnecting…" (the pull's retry is still running).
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
            // own retry with a slow read (8 s): no Reconnecting toast while the wheel turns.
            let lifted = Date()
            let toastWithWheel = reconnectingWhileTheWheelTurns(app, lifted: lifted)
            attach(app, "ptr-2-refreshing-\(mode)")
            XCTAssertNil(toastWithWheel, "a pull to refresh showed a Reconnecting toast beside its own wheel; \(toastWithWheel ?? "")")
            // The read is still out (8 s), but the wheel is gone and the slot closed by now: the toast says
            // what the running retry says with no pull, "Reconnecting…" (2026-12-06: it stayed silent
            // until the read ended, as if the wheel still turned).
            XCTAssertTrue(waitUntil(timeout: 4) { !self.readout(app).contains("lastTurnMs=-1") },
                          "the wheel still turned 4 s after the lift; \(readout(app))")
            let toast = reconnecting(app)
            let spoke = toast.waitForExistence(timeout: 3)
            attach(app, "ptr-2b-after-the-wheel-\(mode)")
            XCTAssertTrue(spoke, "the wheel ended at its deadline with the read still out, and Home's toast stayed silent; \(readout(app))")
            // The read answers: the toast goes.
            XCTAssertTrue(toast.waitForNonExistence(timeout: 10), "the toast stayed after the read answered; \(readout(app))")
            sleep(2)
            // Done: the slot closed, the rows back under the search field, or at the list's top.
            XCTAssertTrue(abs(first.frame.minY - rest) < 2 || abs(first.frame.minY - top) < 2,
                          "the rows moved when the refresh ended (\(first.frame.minY)); \(readout(app))")
            attach(app, "ptr-3-done-\(mode)")
            app.terminate()
        }
    }

    /// A read that never answers, on a live list and over a dropped link (light and dark): while the wheel
    /// turns, no "Reconnecting…" (the dropped link keeps the toast it had); once the wheel has gone at its
    /// deadline, the toast is the one Home shows for a retry with no pull, "Reconnecting…". Before
    /// (2026-12-06), the pull counted as running until its read ended, so the toast stayed silent (or
    /// stayed on what it said before the pull) for as long as the read hung.
    @MainActor
    func testToastAfterTheWheelLiveLight() { toastAfterTheWheel(demo: "home-pull-refresh", mode: "light") }
    @MainActor
    func testToastAfterTheWheelLiveDark() { toastAfterTheWheel(demo: "home-pull-refresh", mode: "dark") }
    @MainActor
    func testToastAfterTheWheelLinkDownLight() { toastAfterTheWheel(demo: "retry-home-offline", mode: "light") }
    @MainActor
    func testToastAfterTheWheelLinkDownDark() { toastAfterTheWheel(demo: "retry-home-offline", mode: "dark") }

    @MainActor
    private func toastAfterTheWheel(demo: String, mode: String) {
        let app = launch(demo, mode: mode, refreshSeconds: 600)
        defer { app.terminate() }
        let name = "\(demo == "home-pull-refresh" ? "live" : "linkdown")-\(mode)"
        let first = app.buttons["home.row.stress-4"]
        XCTAssertTrue(first.waitForExistence(timeout: 30), "rows\n\(app.debugDescription)")
        let banner = app.descendants(matching: .any).matching(identifier: "connection.banner").firstMatch
        if demo == "retry-home-offline" {
            // The dropped link's toast, once the link has been down for its grace.
            XCTAssertTrue(banner.waitForExistence(timeout: 10), "\(name): no toast over a dropped link before the pull")
        } else {
            sleep(1)
        }
        let before = banner.exists ? banner.label : "none"
        attach(app, "toast-\(name)-1-before")
        fullPull(app)
        let lifted = Date()
        let during = readout(app)
        XCTAssertTrue(during.contains("began=1"), "\(name): the full pull did not refresh; \(during)")
        let toastWithWheel = reconnectingWhileTheWheelTurns(app, lifted: lifted)
        attach(app, "toast-\(name)-2-wheel")
        XCTAssertNil(toastWithWheel, "\(name): a Reconnecting toast showed beside the pull's wheel; \(toastWithWheel ?? "")")
        // The wheel goes at its deadline, the read still out.
        XCTAssertTrue(waitUntil(timeout: 4) { !self.readout(app).contains("lastTurnMs=-1") },
                      "\(name): the wheel still turned 4 s after the lift; \(readout(app))")
        let toast = reconnecting(app)
        let spoke = toast.waitForExistence(timeout: 3)
        let shown = banner.exists ? banner.label : "none"
        attach(app, "toast-\(name)-3-after-the-wheel")
        let record = ToastRecord(name: name, before: before, after: shown, readout: readout(app))
        add(record.attachment)
        XCTAssertTrue(spoke, "\(name): the wheel ended at its deadline with the read still out, and Home's toast did not say "
            + "Reconnecting (before the pull: \(before); now: \(shown)); \(readout(app))")
        // It stays while the read is out: a retry with no pull says so until it answers.
        sleep(2)
        XCTAssertTrue(toast.exists, "\(name): the Reconnecting toast went with the read still out; \(readout(app))")
        XCTAssertTrue(readout(app).contains("reading=true"), "\(name): the read ended; \(readout(app))")
    }

    /// What a toast case records: the toast before the pull and after the wheel, and the readout.
    private struct ToastRecord {
        let name: String, before: String, after: String, readout: String
        var attachment: XCTAttachment {
            let attachment = XCTAttachment(string: "\(name): toast before the pull \(before) | after the wheel \(after) | \(readout)")
            attachment.name = "toast-\(name)-record"
            attachment.lifetime = .keepAlways
            return attachment
        }
    }

    /// Home's "Reconnecting…" toast.
    @MainActor
    private func reconnecting(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Reconnecting")).firstMatch
    }

    /// Looks for a Reconnecting toast while the wheel turns (the readout's `refreshing`, read after the
    /// toast so a wheel that ended between the two reads never counts), until the wheel ends or 1.9 s after
    /// the lift. Returns what it saw when both showed at once, else nil.
    @MainActor
    private func reconnectingWhileTheWheelTurns(_ app: XCUIApplication, lifted: Date) -> String? {
        let toast = reconnecting(app)
        while Date().timeIntervalSince(lifted) < 1.9 {
            let showing = toast.exists
            let state = readout(app)
            guard state.contains("refreshing=true") else { return nil }
            if showing { return "toast \(toast.label) with the wheel turning; \(state)" }
        }
        return nil
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "wait")], timeout: 0.2)
        }
        return condition()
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
