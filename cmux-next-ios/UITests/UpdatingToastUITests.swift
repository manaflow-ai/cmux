import XCTest

/// "Updating…" is the app's one top toast, the one "Reconnecting…" uses (Aziz, 2026-12-05, Home on
/// his TestFlight build with an "Updating…" capsule and spinner floating over the tab bar: "also the
/// updating chip below is redundant ui. we already have a toast in the app that's also used in chief
/// and says "Reconnecting", so we should use that same toast as well when updating is happening").
///
/// On `-cmux-mobile-demo updating-home|updating-workspaces` (DemoDriver+UpdatingToast.swift): rows kept
/// from an earlier read show while the list is read again, and the list answers
/// `CMUX_MOBILE_DEMO_UPDATE_SECONDS` after the page shows. Each case watches the screen from the
/// launch, a look every quarter second, and checks:
/// - no "Updating…" anywhere but the top toast: not Home's chip over the tab bar (`home.note.updating`),
///   not Workspaces' subtitle;
/// - the toast waits the shared 10 s bound (`QuietStatusGate.threshold`; it has nothing to tap): absent
///   for 9 s after the launch, showing by 10 s after the rows were seen (with a margin for a busy host),
///   gone once the list answers; a list that answers in 4 s says nothing at all;
/// - the toast sits above the first row, under the top bar, and covers no row;
/// - VoiceOver hears "Updating…" once while it stays up (`CMUX_MOBILE_ANNOUNCEMENT_PROBE`);
/// - "Reconnecting…" and "Updating…" at once show only "Reconnecting…";
/// - a pull to refresh shows only its wheel: the toast goes while the wheel turns (#74996).
/// Each case attaches named frames (`updating-<page>-<step>-<look>`) and its timeline
/// (`…-timeline`, also printed as an `UPDATING-TOAST` line).
final class UpdatingToastUITests: XCTestCase {
    /// The toast must still be absent this long after the launch (it shows 10 s after the rows'
    /// update starts, which is after the launch).
    static let quietAfterLaunch: TimeInterval = 9
    /// The latest the toast may show after the rows were first seen: the 10 s bound plus a busy
    /// host's slack (a look takes up to a second there).
    static let showsBy: TimeInterval = 13.5

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testHomeSaysUpdatingInTheTopToastLight() { slow(.home, "light") }
    @MainActor func testHomeSaysUpdatingInTheTopToastDark() { slow(.home, "dark") }
    @MainActor func testWorkspacesSaysUpdatingInTheTopToastLight() { slow(.workspaces, "light") }
    @MainActor func testWorkspacesSaysUpdatingInTheTopToastDark() { slow(.workspaces, "dark") }

    /// A list that answers in 4 s: nothing says it updated, light and dark, on both pages.
    @MainActor func testAQuickRefreshSaysNothing() {
        for page in [Page.home, .workspaces] {
            for look in ["light", "dark"] { quick(page, look) }
        }
    }

    /// The shell's "Reconnecting…" over Workspaces while its rows update: one toast, Reconnecting.
    @MainActor func testReconnectingWinsOverUpdatingLight() { reconnectingWins("light") }
    @MainActor func testReconnectingWinsOverUpdatingDark() { reconnectingWins("dark") }

    /// A pull to refresh on Home while "Updating…" shows: only the wheel while it turns.
    @MainActor func testAPullShowsOnlyItsWheelLight() { pull("light") }
    @MainActor func testAPullShowsOnlyItsWheelDark() { pull("dark") }

    // MARK: Cases

    enum Page: String {
        case home, workspaces

        var demo: String { "updating-\(rawValue)" }
        var toastID: String { "\(rawValue).updating" }
    }

    @MainActor
    private func slow(_ page: Page, _ look: String) {
        let name = "updating-\(page.rawValue)"
        let launched = Date()
        let app = launch(page, look, updateSeconds: 22)
        defer { app.terminate() }
        var line = Timeline(launched: launched)
        var shotBefore = false
        var shotShowing = false
        var announcedWhileUp: String?
        let deadline = launched.addingTimeInterval(45)
        while Date() < deadline {
            let seen = line.look(app, page)
            if seen.rows, !shotBefore, line.since(seen.at) >= 4, seen.toast == nil {
                // The rows, updating, before the bound: nothing says it.
                attach(app, "\(name)-0-before-\(look)")
                shotBefore = true
            }
            if let toast = seen.toast, !shotShowing {
                // Let the toast's entrance finish before the frame.
                settle(0.6)
                attach(app, "\(name)-1-showing-\(look)")
                checkPlace(app, toast: toast, page: page, name: "\(name)-\(look)")
                shotShowing = true
            }
            if shotShowing, seen.toast != nil, line.since(seen.at) - (line.toastAt ?? 0) > 3, announcedWhileUp == nil {
                // Up for 3 s: VoiceOver heard it once, not once per redraw.
                announcedWhileUp = announcements(app)
            }
            if shotShowing, seen.toast == nil, line.toastGoneAt != nil {
                settle(0.6)
                attach(app, "\(name)-2-gone-\(look)")
                break
            }
            settle(0.25)
        }
        note(name + "-" + look, line.summary + " announcedWhileUp=\(announcedWhileUp ?? "-") announcedAfter=\(announcements(app))")
        XCTAssertNil(line.strayAt, "\(name): \"Updating…\" outside the top toast at \(f(line.strayAt)) s (\(line.strayWhere ?? "?"))")
        guard let rowsAt = line.rowsAt else {
            XCTFail("\(name): no rows\n\(app.debugDescription)")
            return
        }
        guard let toastAt = line.toastAt else {
            XCTFail("\(name): the top toast never said Updating…")
            return
        }
        XCTAssertGreaterThanOrEqual(toastAt, Self.quietAfterLaunch, "\(name): Updating… showed \(f(toastAt)) s after the launch")
        XCTAssertLessThanOrEqual(toastAt - rowsAt, Self.showsBy, "\(name): Updating… showed \(f(toastAt - rowsAt)) s after the rows")
        XCTAssertNotNil(line.toastGoneAt, "\(name): the toast stayed after the list answered")
        XCTAssertEqual(count("Updating", in: announcedWhileUp ?? ""), 1, "\(name): VoiceOver heard \(announcedWhileUp ?? "nothing")")
        XCTAssertEqual(count("Updating", in: announcements(app)), 1, "\(name): VoiceOver heard \(announcements(app))")
    }

    @MainActor
    private func quick(_ page: Page, _ look: String) {
        let name = "updating-\(page.rawValue)-quick"
        let launched = Date()
        let app = launch(page, look, updateSeconds: 4)
        defer { app.terminate() }
        var line = Timeline(launched: launched)
        var shot = false
        while line.since(Date()) < 16 {
            let seen = line.look(app, page)
            if seen.rows, !shot, line.since(seen.at) >= 3 {
                attach(app, "\(name)-0-updating-\(look)")
                shot = true
            }
            settle(0.25)
        }
        attach(app, "\(name)-1-answered-\(look)")
        note(name + "-" + look, line.summary + " announced=\(announcements(app))")
        XCTAssertNotNil(line.rowsAt, "\(name): no rows\n\(app.debugDescription)")
        XCTAssertNil(line.toastAt, "\(name): a 4 s refresh said Updating… at \(f(line.toastAt)) s")
        XCTAssertNil(line.strayAt, "\(name): \"Updating…\" outside the top toast at \(f(line.strayAt)) s (\(line.strayWhere ?? "?"))")
        XCTAssertEqual(count("Updating", in: announcements(app)), 0, "\(name): VoiceOver heard \(announcements(app))")
    }

    @MainActor
    private func reconnectingWins(_ look: String) {
        let name = "updating-workspaces-reconnecting"
        let launched = Date()
        let app = launch(.workspaces, look, updateSeconds: 30, banner: "reconnecting")
        defer { app.terminate() }
        var line = Timeline(launched: launched)
        let reconnecting = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Reconnecting")).firstMatch
        var reconnectingSeen = false
        while line.since(Date()) < 18 {
            _ = line.look(app, .workspaces)
            if reconnecting.exists { reconnectingSeen = true }
            settle(0.25)
        }
        attach(app, "\(name)-1-both-\(look)")
        note(name + "-" + look, line.summary + " reconnecting=\(reconnectingSeen)")
        XCTAssertNotNil(line.rowsAt, "\(name): no rows\n\(app.debugDescription)")
        XCTAssertTrue(reconnectingSeen && reconnecting.exists, "\(name): no Reconnecting…\n\(app.debugDescription)")
        XCTAssertNil(line.toastAt, "\(name): Updating… showed beside Reconnecting… at \(f(line.toastAt)) s")
        XCTAssertNil(line.strayAt, "\(name): \"Updating…\" outside the top toast at \(f(line.strayAt)) s (\(line.strayWhere ?? "?"))")
    }

    @MainActor
    private func pull(_ look: String) {
        let name = "updating-home-pull"
        let launched = Date()
        let app = launch(.home, look, updateSeconds: 90, refreshSeconds: 8)
        defer { app.terminate() }
        let toast = app.descendants(matching: .any)[Page.home.toastID]
        guard toast.waitForExistence(timeout: 30) else {
            attach(app, "\(name)-missing-\(look)")
            XCTFail("\(name): the top toast never said Updating…\n\(app.debugDescription)")
            return
        }
        settle(0.6)
        attach(app, "\(name)-0-showing-\(look)")
        fullPull(app)
        // While the wheel turns (the rig's read takes 8 s), the toast is gone: read before any frame.
        var gone = false
        for _ in 0..<12 where !gone {
            gone = !toast.exists
            if !gone { settle(0.25) }
        }
        let during = readout(app)
        attach(app, "\(name)-1-pulling-\(look)")
        XCTAssertTrue(during.contains("refreshing=true"), "\(name): the wheel stopped before the toast was read; \(during)")
        XCTAssertTrue(gone, "\(name): Updating… stayed beside the pull's wheel; \(during)")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Reconnecting")).firstMatch.exists,
                       "\(name): a pull to refresh showed Reconnecting…")
        // The pull's read ends and the rows are still the kept ones: the toast says it again.
        XCTAssertTrue(toast.waitForExistence(timeout: 20), "\(name): Updating… did not come back after the pull")
        settle(0.6)
        attach(app, "\(name)-2-after-\(look)")
        note(name + "-" + look, "launched+\(f(Date().timeIntervalSince(launched))) during=\(during) announced=\(announcements(app))")
    }

    // MARK: Looks

    /// What the screen showed, look by look, in seconds after the launch.
    private struct Timeline {
        let launched: Date
        var rowsAt: TimeInterval?
        var toastAt: TimeInterval?
        var toastGoneAt: TimeInterval?
        var strayAt: TimeInterval?
        var strayWhere: String?
        var looks = 0

        func since(_ date: Date) -> TimeInterval { date.timeIntervalSince(launched) }

        struct Look {
            let at: Date
            let rows: Bool
            let toast: XCUIElement?
        }

        @MainActor
        mutating func look(_ app: XCUIApplication, _ page: Page) -> Look {
            looks += 1
            let at = Date()
            let row = page == .home ? app.buttons["home.row.stress-4"]
                : app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row.")).firstMatch
            let rows = row.exists
            if rows, rowsAt == nil { rowsAt = since(at) }
            let toast = app.descendants(matching: .any)[page.toastID]
            let shows = toast.exists
            if shows, toastAt == nil { toastAt = since(at) }
            if !shows, toastAt != nil, toastGoneAt == nil { toastGoneAt = since(at) }
            // "Updating…" anywhere else: Home's chip, Workspaces' subtitle, a second toast.
            let stray = app.descendants(matching: .any).matching(NSPredicate(
                format: "label CONTAINS[c] %@ AND identifier != %@ AND identifier != %@", "Updating", page.toastID, "debug.announcements"))
            if strayAt == nil, stray.firstMatch.exists {
                strayAt = since(at)
                let element = stray.firstMatch
                strayWhere = "\(element.identifier.isEmpty ? element.elementType.rawValue.description : element.identifier) "
                    + "\"\(element.label)\" at y=\(Int(element.frame.minY))"
            }
            return Look(at: at, rows: rows, toast: shows ? toast : nil)
        }

        var summary: String {
            "looks=\(looks) rows=\(UpdatingToastUITests.f(rowsAt)) toast=\(UpdatingToastUITests.f(toastAt)) "
                + "gone=\(UpdatingToastUITests.f(toastGoneAt)) stray=\(UpdatingToastUITests.f(strayAt)) \(strayWhere ?? "")"
        }
    }

    /// The toast is the top one: under the top bar, above the first row, covering none.
    @MainActor
    private func checkPlace(_ app: XCUIApplication, toast: XCUIElement, page: Page, name: String) {
        let frame = toast.frame
        let row = page == .home ? app.buttons["home.row.stress-0"]
            : app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row.")).firstMatch
        let tabBar = app.tabBars.firstMatch
        note("\(name)-place", "toast=\(Int(frame.minY))-\(Int(frame.maxY)) x=\(Int(frame.minX))-\(Int(frame.maxX)) "
             + "row=\(row.exists ? "\(Int(row.frame.minY))" : "-") tabBar=\(tabBar.exists ? "\(Int(tabBar.frame.minY))" : "-") "
             + "screen=\(Int(app.frame.height))")
        XCTAssertLessThan(frame.midY, app.frame.height / 3, "\(name): the toast is not at the top (\(frame))")
        if row.exists, row.isHittable {
            XCTAssertLessThanOrEqual(frame.maxY, row.frame.minY + 1, "\(name): the toast covers the first row")
        }
        XCTAssertTrue(toast.label.contains("Updating"), "\(name): the toast says \(toast.label)")
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ page: Page, _ look: String, updateSeconds: Double, refreshSeconds: Double? = nil,
                        banner: String? = nil) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_ANNOUNCEMENT_PROBE"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPDATE_SECONDS"] = "\(updateSeconds)"
        if let refreshSeconds { app.launchEnvironment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] = "\(refreshSeconds)" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmux-mobile-demo", page.demo]
        if let banner { app.launchArguments += ["-cmux-mobile-banner-demo", banner] }
        app.launch()
        // The space chooser, when the mock account asks (its first row, Personal).
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 4) { choose.buttons.element(boundBy: 0).tap() }
        return app
    }

    /// What the toasts told VoiceOver ("-" for nothing; "missing" without the probe).
    @MainActor
    private func announcements(_ app: XCUIApplication) -> String {
        let probe = app.descendants(matching: .any)["debug.announcements"]
        return probe.exists ? probe.label : "missing"
    }

    private func count(_ word: String, in text: String) -> Int {
        text.components(separatedBy: word).count - 1
    }

    /// From the top of the list to the bottom of the screen, slowly, then let go
    /// (HomePullToRefreshUITests' full pull).
    @MainActor
    private func fullPull(_ app: XCUIApplication) {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: 0.25))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: 0.995))
        top.press(forDuration: 0.1, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// The pull control's own state (DEBUG, with the rig's refresh).
    @MainActor
    private func readout(_ app: XCUIApplication) -> String {
        let element = app.descendants(matching: .any)["list.pullToRefresh.readout"]
        return element.exists ? "readout: \(element.value as? String ?? "?")" : "readout: missing"
    }

    private func settle(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    static func f(_ value: TimeInterval?) -> String { value.map { String(format: "%.2f", $0) } ?? "-" }
    private func f(_ value: TimeInterval?) -> String { Self.f(value) }

    @MainActor
    private func note(_ name: String, _ line: String) {
        print("UPDATING-TOAST \(name) \(line)")
        let attachment = XCTAttachment(string: line)
        attachment.name = "\(name)-timeline"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
