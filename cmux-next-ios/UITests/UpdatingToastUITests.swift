import XCTest

/// "Updating…" is the app's one top toast, the one "Reconnecting…" uses (Aziz, 2026-12-05, Home on
/// his TestFlight build with an "Updating…" capsule and spinner floating over the tab bar: "also the
/// updating chip below is redundant ui. we already have a toast in the app that's also used in chief
/// and says "Reconnecting", so we should use that same toast as well when updating is happening").
///
/// On `-cmux-mobile-demo updating-home|updating-workspaces` (DemoDriver+UpdatingToast.swift): the list's
/// rows become rows kept from an earlier read at an instant this test picks (`CMUX_MOBILE_DEMO_UPDATE_AT`,
/// the wall clock the simulator shares with the runner), and the list answers
/// `CMUX_MOBILE_DEMO_UPDATE_SECONDS` after it. Each case looks at the screen every quarter second or so,
/// times each look from that instant, and checks:
/// - no "Updating…" anywhere but the top toast: not Home's chip over the tab bar (`home.note.updating`),
///   not Workspaces' subtitle (each look reads one snapshot of the screen; a stray counts on two looks
///   in a row, since the toast's text can show a frame before the toast as it comes in);
/// - the toast waits the shared 10 s bound (`QuietStatusGate.threshold`; it has nothing to tap): no look
///   shows it before 9 s, a look between 3 s and 9 s shows nothing, it shows by 13.5 s (the bound and a
///   busy host's slack), and it goes once the list answers; a list that answers in 4 s says nothing;
/// - the toast is at the top and covers nothing: Home's list moves down by at least its height (its
///   first pinned chat, `home.pin.stress-0`), and on Workspaces it floats above the first row's text;
/// - VoiceOver hears "Updating…" once while it stays up (`CMUX_MOBILE_ANNOUNCEMENT_PROBE`);
/// - "Reconnecting…" and "Updating…" at once show only "Reconnecting…";
/// - a pull to refresh shows only its wheel: the toast goes while the wheel turns (#74996).
/// Each case attaches named frames (`updating-<page>-<step>-<look>`) and its timeline
/// (`…-timeline`, also printed as an `UPDATING-TOAST` line).
final class UpdatingToastUITests: XCTestCase {
    /// No look may show the toast before this, after the update started (the bound is 10 s).
    static let quietFor: TimeInterval = 9
    /// The latest the toast may show: the 10 s bound plus a busy host's slack (a look takes up to a
    /// second there).
    static let showsBy: TimeInterval = 13.5
    /// How far ahead of the launch the update starts: past the launch and the space chooser.
    static let startLead: TimeInterval = 16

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
        let update: TimeInterval = 22
        let (app, start) = launch(page, look, updateSeconds: update)
        defer { app.terminate() }
        var line = Timeline(start: start)
        var shotBefore = false
        var shotShowing = false
        var topBefore: CGFloat?
        var announcedWhileUp: String?
        while line.now < update + 8 {
            let seen = line.look(app, page)
            if seen.rows, !shotBefore, seen.t >= 4, seen.toast == nil {
                // The rows, updating, before the bound: nothing says it.
                attach(app, "\(name)-0-before-\(look)")
                shotBefore = true
                topBefore = seen.firstTop
            }
            if seen.toast != nil, !shotShowing {
                // Let the toast's entrance finish before the frame.
                settle(0.6)
                attach(app, "\(name)-1-showing-\(look)")
                checkPlace(app, page: page, name: "\(name)-\(look)", topBefore: topBefore)
                shotShowing = true
            }
            if shotShowing, seen.toast != nil, seen.t - (line.toastAt ?? 0) > 3, announcedWhileUp == nil {
                // Up for 3 s: VoiceOver heard it once, not once per redraw.
                announcedWhileUp = announcements(app)
            }
            if shotShowing, seen.toast == nil, line.toastGoneAt != nil {
                settle(0.6)
                attach(app, "\(name)-2-gone-\(look)")
                break
            }
            settle(0.2)
        }
        note(name + "-" + look, line.summary + " announcedWhileUp=\(announcedWhileUp ?? "-") announcedAfter=\(announcements(app))")
        XCTAssertNil(line.strayAt, "\(name): \"Updating…\" outside the top toast at \(f(line.strayAt)) s (\(line.strayWhere ?? "?"))")
        XCTAssertNotNil(line.rowsAt, "\(name): no rows\n\(app.debugDescription)")
        XCTAssertNotNil(line.quietLookAt, "\(name): no look between 3 s and 9 s (a slow host): the bound was not seen")
        guard let toastAt = line.toastAt else {
            XCTFail("\(name): the top toast never said Updating…")
            return
        }
        XCTAssertGreaterThanOrEqual(toastAt, Self.quietFor, "\(name): Updating… showed \(f(toastAt)) s after the update started")
        XCTAssertLessThanOrEqual(toastAt, Self.showsBy, "\(name): Updating… showed only \(f(toastAt)) s after the update started")
        if let gone = line.toastGoneAt {
            XCTAssertGreaterThanOrEqual(gone, update - 0.5, "\(name): the toast went at \(f(gone)) s, before the list answered")
        } else {
            XCTFail("\(name): the toast stayed after the list answered")
        }
        XCTAssertEqual(count("Updating", in: announcedWhileUp ?? ""), 1, "\(name): VoiceOver heard \(announcedWhileUp ?? "nothing")")
        XCTAssertEqual(count("Updating", in: announcements(app)), 1, "\(name): VoiceOver heard \(announcements(app))")
    }

    @MainActor
    private func quick(_ page: Page, _ look: String) {
        let name = "updating-\(page.rawValue)-quick"
        let (app, start) = launch(page, look, updateSeconds: 4)
        defer { app.terminate() }
        var line = Timeline(start: start)
        var shot = false
        while line.now < 16 {
            let seen = line.look(app, page)
            if seen.rows, !shot, seen.t >= 2.5 {
                attach(app, "\(name)-0-updating-\(look)")
                shot = true
            }
            settle(0.2)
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
        let (app, start) = launch(.workspaces, look, updateSeconds: 30, banner: "reconnecting")
        defer { app.terminate() }
        var line = Timeline(start: start)
        let reconnecting = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Reconnecting")).firstMatch
        var reconnectingSeen = false
        while line.now < 16 {
            _ = line.look(app, .workspaces)
            if reconnecting.exists { reconnectingSeen = true }
            settle(0.2)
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
        let (app, start) = launch(.home, look, updateSeconds: 90, refreshSeconds: 8)
        defer { app.terminate() }
        let toast = app.descendants(matching: .any)[Page.home.toastID]
        guard toast.waitForExistence(timeout: max(5, start.timeIntervalSinceNow) + 20) else {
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
        note(name + "-" + look, "start=\(String(format: "%.3f", start.timeIntervalSince1970)) at=\(f(-start.timeIntervalSinceNow)) "
             + "during=\(during) announced=\(announcements(app))")
    }

    // MARK: Looks

    /// What the screen showed, look by look, in seconds after the update started.
    private struct Timeline {
        let start: Date
        var rowsAt: TimeInterval?
        var toastAt: TimeInterval?
        var toastGoneAt: TimeInterval?
        var strayAt: TimeInterval?
        var strayWhere: String?
        /// A look between 3 s and 9 s with no toast: the bound was seen, not skipped over.
        var quietLookAt: TimeInterval?
        var firstLookAt: TimeInterval?
        var looks = 0
        /// Looks whose snapshot failed.
        var missed = 0
        /// An "Updating…" outside the toast on the last look, not yet seen twice.
        var strayFirstSeen: (t: TimeInterval, at: String)?
        /// Ones seen on a single look only (the toast's text as it comes in).
        var strayGlimpses = 0

        var now: TimeInterval { Date().timeIntervalSince(start) }

        struct Look {
            let t: TimeInterval
            let rows: Bool
            /// The toast's frame, nil when it is not on screen.
            let toast: CGRect?
            /// The top of the list's first item: Home's first pinned chat, Workspaces' first row.
            var firstTop: CGFloat?
        }

        /// One snapshot of the whole screen per look, read in memory: an element that goes between two
        /// queries (the toast when the list answers) cannot fail the read.
        @MainActor
        mutating func look(_ app: XCUIApplication, _ page: Page) -> Look {
            looks += 1
            let t = now
            if firstLookAt == nil { firstLookAt = t }
            // A read that fails says nothing about the screen: not "the toast went".
            guard let root = try? app.snapshot() else {
                missed += 1
                return Look(t: t, rows: false, toast: nil, firstTop: nil)
            }
            var all: [XCUIElementSnapshot] = []
            Self.flatten(root, into: &all)
            let rows = all.contains { page == .home ? $0.identifier == "home.row.stress-4" : $0.identifier.hasPrefix("workspace.row.") }
            if rows, rowsAt == nil, t >= 0 { rowsAt = t }
            let toast = all.first { $0.identifier == page.toastID }
            let shows = toast != nil
            if shows, toastAt == nil { toastAt = t }
            if !shows, toastAt != nil, toastGoneAt == nil { toastGoneAt = t }
            if !shows, quietLookAt == nil, t >= 3, t < UpdatingToastUITests.quietFor { quietLookAt = t }
            // "Updating…" anywhere else: Home's chip, Workspaces' subtitle, a second toast. The toast's
            // own text is an element inside its frame. As the toast comes in, its text can show a frame
            // before the toast carries its identifier, so a stray counts only on two looks in a row
            // (the chip and the subtitle stayed for seconds).
            if strayAt == nil {
                let toastFrame = toast.map { $0.frame.insetBy(dx: -2, dy: -2) } ?? .null
                let stray = all.first { element in
                    guard element.label.localizedCaseInsensitiveContains("Updating"),
                          element.identifier != page.toastID, element.identifier != "debug.announcements" else { return false }
                    return toastFrame.isNull || !toastFrame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
                }
                if let stray {
                    let at = "\(stray.identifier.isEmpty ? "type \(stray.elementType.rawValue)" : stray.identifier) "
                        + "\"\(stray.label)\" at y=\(Int(stray.frame.minY))"
                    if let first = strayFirstSeen {
                        strayAt = first.t
                        strayWhere = first.at
                    } else {
                        strayFirstSeen = (t, at)
                    }
                } else {
                    if strayFirstSeen != nil { strayGlimpses += 1 }
                    strayFirstSeen = nil
                }
            }
            let first = all.first { page == .home ? $0.identifier == "home.pin.stress-0" : $0.identifier.hasPrefix("workspace.row.") }
            return Look(t: t, rows: rows, toast: toast?.frame, firstTop: first?.frame.minY)
        }

        private static func flatten(_ element: XCUIElementSnapshot, into all: inout [XCUIElementSnapshot]) {
            all.append(element)
            for child in element.children { flatten(child, into: &all) }
        }

        var summary: String {
            let f = UpdatingToastUITests.f
            return "start=\(String(format: "%.3f", start.timeIntervalSince1970)) looks=\(looks) missed=\(missed) first=\(f(firstLookAt)) rows=\(f(rowsAt)) "
                + "quiet=\(f(quietLookAt)) toast=\(f(toastAt)) gone=\(f(toastGoneAt)) stray=\(f(strayAt)) \(strayWhere ?? "") glimpses=\(strayGlimpses)"
        }
    }

    /// The toast is the top one: under the top bar, above the list's first item, covering none.
    /// `topBefore`: that item's top before the toast came.
    @MainActor
    private func checkPlace(_ app: XCUIApplication, page: Page, name: String, topBefore: CGFloat?) {
        // Snapshots: each frame and the toast's words from one read.
        guard let toast = try? app.descendants(matching: .any)[page.toastID].snapshot() else {
            XCTFail("\(name): the toast went before its place was read")
            return
        }
        let frame = toast.frame
        let first = page == .home ? app.buttons["home.pin.stress-0"]
            : app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row.")).firstMatch
        let firstFrame = (try? first.snapshot())?.frame
        let screen = app.frame.height
        note("\(name)-place", "toast=\(Int(frame.minY))-\(Int(frame.maxY)) x=\(Int(frame.minX))-\(Int(frame.maxX)) "
             + "first=\(firstFrame.map { "\(Int($0.minY))-\(Int($0.maxY))" } ?? "-") firstBefore=\(topBefore.map { "\(Int($0))" } ?? "-") "
             + "screen=\(Int(screen))")
        XCTAssertLessThan(frame.midY, screen / 3, "\(name): the toast is not at the top (\(frame))")
        guard let firstFrame else {
            XCTFail("\(name): no first item to place the toast against\n\(app.debugDescription)")
            return
        }
        if page == .home {
            // Home's list makes room for its toast (`cmuxMobileBanner`'s inset): its first pinned chat
            // moved down by at least the toast's height.
            if let topBefore {
                XCTAssertGreaterThanOrEqual(firstFrame.minY - topBefore, frame.height - 1,
                                            "\(name): the list moved \(Int(firstFrame.minY - topBefore)) pt for a \(Int(frame.height)) pt toast")
            } else {
                XCTFail("\(name): no look before the toast measured the first pinned chat")
            }
        } else {
            // Workspaces' toast floats over the list's top, as its Reconnecting… does (SPEC 7.4: the
            // rows stay put when it comes and goes), over the section's title: never the row's text.
            XCTAssertLessThan(frame.maxY, firstFrame.midY, "\(name): the toast covers the first row's text")
        }
        XCTAssertTrue(toast.label.contains("Updating"), "\(name): the toast says \(toast.label)")
    }

    // MARK: Helpers

    /// Launches the scene with its update starting ``startLead`` from now; returns that instant.
    @MainActor
    private func launch(_ page: Page, _ look: String, updateSeconds: Double, refreshSeconds: Double? = nil,
                        banner: String? = nil) -> (XCUIApplication, Date) {
        XCUIDevice.shared.orientation = .portrait
        let start = Date().addingTimeInterval(Self.startLead)
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_ANNOUNCEMENT_PROBE"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPDATE_AT"] = String(start.timeIntervalSince1970)
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPDATE_SECONDS"] = "\(updateSeconds)"
        if let refreshSeconds { app.launchEnvironment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] = "\(refreshSeconds)" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmux-mobile-demo", page.demo]
        if let banner { app.launchArguments += ["-cmux-mobile-banner-demo", banner] }
        app.launch()
        // The space chooser, when the mock account asks (its first row, Personal).
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 4) { choose.buttons.element(boundBy: 0).tap() }
        return (app, start)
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
