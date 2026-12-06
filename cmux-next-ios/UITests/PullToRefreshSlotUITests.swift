import XCTest

/// Aziz, 2026-12-05, comparing the app with Mail on his iPhone (two recordings): "compare mail app pull
/// to refresh to ours. the duration over their refresh is graceful even without new content. also, our
/// pull to refresh spinner overlays over the first list row a bit towards the end in both chiefs and
/// workspaces lists."
///
/// Each test pulls Home's Chiefs list or the Workspaces list all the way while the list rig's read takes
/// `fetch` seconds (6 by default), then checks what Mail does:
/// - while the wheel turns, the rows rest a 60 pt slot lower than before the pull, under the wheel;
/// - frame by frame (the app's DEBUG ledger, read from the drawn layers), the wheel never drew over the
///   first row or header while it turned or shrank away;
/// - a read that answers at once still holds the rows in the slot for Mail's 0.7 s after the finger lifts,
///   and none holds them past `ListPullToRefresh.longestHoldAfterLift` (2 s) after it: a read that never
///   answers (Aziz's iPhone, 2026-12-05, Workspaces: "it also gets stuck on spinning every time") ends
///   there too, the read carrying on unseen;
/// - once done, the rows are back where they were and stay there: the slot never opens again without
///   a new pull. On Home a read still out after the wheel speaks in its toast ("Reconnecting…", as a read
///   with no pull does), which takes its room above the rows until the read answers: the rows rest under it.
/// Frames of each moment are attached; the run's video is the frame-by-frame proof.
final class PullToRefreshSlotUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: Home's Chiefs list

    @MainActor func testHomeLight() { home(mode: "light") }
    @MainActor func testHomeDark() { home(mode: "dark") }
    /// Aziz's Home: one Chief row.
    @MainActor func testHomeOneRowLight() { home(mode: "light", rows: 1) }
    @MainActor func testHomeOneRowDark() { home(mode: "dark", rows: 1) }
    /// The Mac's link down (kept rows under "Can't reach"): the pull reconnects, the toast it had stays.
    @MainActor func testHomeLinkDownDark() { home(mode: "dark", demo: "retry-home-offline") }
    /// A read that never answers: the wheel goes 2 s after the lift.
    @MainActor func testHomeReadNeverAnswersLight() { home(mode: "light", rows: 1, fetch: 600) }

    // MARK: Workspaces

    @MainActor func testWorkspacesLight() { workspaces(mode: "light") }
    @MainActor func testWorkspacesDark() { workspaces(mode: "dark") }
    /// The last refresh failed ("Couldn't refresh · last known").
    @MainActor func testWorkspacesLinkDownLight() { workspaces(mode: "light", demo: "retry-refresh-failed") }
    /// The largest accessibility text size: the slot is the same 60 pt, the rows taller.
    @MainActor func testWorkspacesLargeTypeDark() { workspaces(mode: "dark", largeType: true) }
    /// A read that answers at once: Mail's hold, not a flick of the wheel.
    @MainActor func testWorkspacesInstantReadLight() { workspaces(mode: "light", fetch: 0) }
    /// A read that never answers (Aziz's iPhone, 2026-12-05): the wheel goes 2 s after the lift.
    @MainActor func testWorkspacesReadNeverAnswersDark() { workspaces(mode: "dark", fetch: 600) }

    // MARK: One Mac asleep

    /// Two Macs, MacBook Pro asleep with its link still open, so its read never answers: the wheel goes at
    /// the 2 s deadline, Mac Studio's rows and the asleep Mac's own rows and line still on screen.
    @MainActor func testWorkspacesOneMacAsleepLight() { workspaces(mode: "light", demo: Self.asleep, fetch: 600) }
    @MainActor func testWorkspacesOneMacAsleepDark() { workspaces(mode: "dark", demo: Self.asleep, fetch: 600) }
    /// Home for the asleep Mac: once the wheel has gone with the read still out, "Reconnecting…" in the
    /// toast, as with no pull.
    @MainActor func testHomeOneMacAsleepLight() { home(mode: "light", demo: Self.asleepHome, fetch: 600) }
    @MainActor func testHomeOneMacAsleepDark() { home(mode: "dark", demo: Self.asleepHome, fetch: 600) }

    private static let asleep = "pull-one-mac-asleep"
    private static let asleepHome = "pull-one-mac-asleep-home"

    /// The case's word in its frames' names.
    private func variant(_ demo: String?) -> String {
        switch demo {
        case nil, "home-pull-refresh"?: ""
        case Self.asleep?, Self.asleepHome?: "-one-asleep"
        default: "-linkdown"
        }
    }

    // MARK: The screens

    @MainActor
    private func home(mode: String, rows: Int? = nil, demo: String = "home-pull-refresh", fetch: Double = 6) {
        let app = XCUIApplication()
        app.launchArguments += ["-cmuxMobile.settings.appearance", mode]
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let rows { app.launchEnvironment["CMUX_MOBILE_HOME_PULL_ROWS"] = "\(rows)" }
        prepare(app, fetch: fetch)
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-demo", demo]
        app.launch()
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 5) { app.buttons.element(boundBy: 0).tap() }
        defer { app.terminate() }
        let row = app.buttons[rows == nil ? "home.row.stress-4" : "home.row.stress-0"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "Home's rows\n\(app.debugDescription)")
        let name = "home\(rows.map { "-\($0)row" } ?? "")\(variant(demo))\(fetch > 60 ? "-noanswer" : "")-\(mode)"
        pull(app, row: row, name: name, fetch: fetch, start: CGVector(dx: 0.33, dy: 0.25), home: true)
        if demo == Self.asleepHome {
            // The asleep Mac's read is still out: the toast a retry with no pull shows.
            let toast = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Reconnecting")).firstMatch
            XCTAssertTrue(toast.waitForExistence(timeout: 3), "\(name): no Reconnecting toast after the wheel\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["home.row.stress-0"].exists, "\(name): the asleep Mac's kept rows went")
            attach(app, "\(name)-4-after-the-wheel")
        }
    }

    @MainActor
    private func workspaces(mode: String, demo: String? = nil, largeType: Bool = false, fetch: Double = 6) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        prepare(app, fetch: fetch)
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", mode]
        if let demo { app.launchArguments += ["-cmux-mobile-demo", demo] }
        if largeType { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launch()
        app.passFirstRunSetup()
        defer { app.terminate() }
        let row = app.buttons["workspace.row.ws-cmux"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the Workspaces rows\n\(app.debugDescription)")
        let name = "workspaces\(variant(demo))\(largeType ? "-largetype" : "")\(fetch == 0 ? "-instant" : "")\(fetch > 60 ? "-noanswer" : "")-\(mode)"
        pull(app, row: row, name: name, fetch: fetch, start: CGVector(dx: 0.5, dy: 0.3))
        if demo == Self.asleep {
            // The awake Mac's rows, and the asleep Mac's kept rows under its line saying so.
            XCTAssertTrue(row.exists, "\(name): Mac Studio's rows went\n\(app.debugDescription)")
            let asleep = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Asleep")).firstMatch
            XCTAssertTrue(asleep.waitForExistence(timeout: 3), "\(name): nothing says the MacBook Pro is asleep\n\(app.debugDescription)")
            let kept = app.buttons["workspace.row.ws-zed"].firstMatch
            if !kept.exists { app.swipeUp() }
            XCTAssertTrue(kept.waitForExistence(timeout: 3), "\(name): the asleep Mac's kept rows went\n\(app.debugDescription)")
            attach(app, "\(name)-4-after-the-wheel")
        }
    }

    /// The list rig's read (`fetch` seconds) and the refresh ledger.
    private func prepare(_ app: XCUIApplication, fetch: Double) {
        app.launchEnvironment["CMUX_MOBILE_LIST_REFRESH_SECONDS"] = "\(fetch)"
        app.launchEnvironment["CMUX_MOBILE_REFRESH_LEDGER"] = "1"
    }

    // MARK: The pull

    /// A short pull first opens the search drawer above the rows (it stays open, as on a phone), which
    /// is where the rows rest; then a full pull, held, and let go.
    @MainActor
    private func pull(_ app: XCUIApplication, row: XCUIElement, name: String, fetch: Double, start: CGVector, home: Bool = false) {
        sleep(1)
        attach(app, "\(name)-1-idle")
        let top = row.frame.minY
        let reveal = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: top + 10))
        reveal.press(forDuration: 0.1, thenDragTo: reveal.withOffset(CGVector(dx: 0, dy: 110)),
                     withVelocity: .slow, thenHoldForDuration: 0.4)
        sleep(1)
        let rest = row.frame.minY
        // At most the search drawer opened (taller at the largest text sizes).
        XCTAssertLessThan(rest - top, 140, "\(name): a short pull refreshed (the rows stayed \(rest - top) pt down)")
        let before = ledger(app)
        XCTAssertEqual(before.began, 0, "\(name): a short pull refreshed; \(before)")
        // The top toast's room at rest (a dropped link's "Offline"), to tell its room from the slot later.
        let roomAtRest = bannerRoom(app)
        // How far the rows are from where they rest, the toast's room counted: 0 at rest, under a toast that
        // came (or without one that went) too. The slot's 60 pt never reads as the toast's room (52 pt).
        let offRest = { () -> CGFloat in
            let moved = row.frame.minY - rest
            let room = self.bannerRoom(app) - roomAtRest
            return abs(moved - room) < abs(moved) ? moved - room : moved
        }

        // Top of the list to the bottom of the screen. A read that answers at once is pulled fast, so the
        // finger lifts before the refresh's own minimum (as a person's does) and Mail's hold shows.
        let from = app.coordinate(withNormalizedOffset: start)
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: start.dx, dy: 0.995))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: fetch == 0 ? .fast : .slow, thenHoldForDuration: 0.25)
        let lifted = Date()
        // The rows spring back into the slot and rest there while the read is out: a slot lower than
        // before the pull, never back up under the wheel. The pull arms about 3 s before the finger
        // lifts (the slow drag goes on to the bottom of the screen), so the read's `fetch` seconds
        // end about `fetch - 3` s after the lift: 1.5 s of samples are all inside it.
        // Only reads that came back within 1.9 s of the lift count: before the 2 s deadline can close the
        // slot. On a loaded host one read of the row takes most of a second (aws-m4pro-8, 2026-12-06: two
        // reads in 1.5 s, the second back after the close had begun).
        var during: [CGFloat] = []
        if fetch > 0 {
            while Date().timeIntervalSince(lifted) < 1.5 {
                let moved = row.frame.minY - rest
                guard Date().timeIntervalSince(lifted) < 1.9 else { break }
                during.append(moved)
                if during.count == 1 { attach(app, "\(name)-2-refreshing") }
            }
        } else {
            attach(app, "\(name)-2-refreshing")
        }
        // Never past the deadline, 2 s after the lift, whatever the read does. The wheel's own end (its
        // trace's `E`), not the read's: a read that never answers never counts as ended.
        let ended = waitUntil(timeout: 8) { self.ledger(app).liftToEndMs >= 0 }
        // Home: once the wheel has gone with its read still out, the toast says "Reconnecting…" (as a read with
        // no pull does) and takes its room above the rows; it goes when the read answers. A read that answers
        // is waited for, so the watch below sees no toast come or go; one that never does keeps it.
        if home, fetch <= 60 {
            _ = waitUntil(timeout: fetch + 5) { self.homeReading(app) == false }
            sleep(1)
        }
        let back = waitUntil(timeout: 5) { abs(offRest()) < 2 }
        // At rest it stays: the slot never opens again without a new pull (a 2 s watch).
        var afterwards: [CGFloat] = []
        let watched = Date()
        while Date().timeIntervalSince(watched) < 2 { afterwards.append(offRest()) }
        let after = ledger(app)
        attach(app, "\(name)-3-done")
        // The record first, so a failing run keeps the wheel's trace.
        let record = XCTAttachment(string: "\(name): before \(before.raw) | after \(after.raw) | rows moved during the refresh \(during) | after it \(afterwards) | rest \(rest), top \(top), now \(row.frame.minY)")
        record.name = "\(name)-ledger"
        record.lifetime = .keepAlways
        add(record)

        if fetch > 0 {
            XCTAssertGreaterThanOrEqual(during.count, 1, "\(name): no frame read while the refresh ran")
            for (index, moved) in during.enumerated() {
                XCTAssertGreaterThan(moved, 45, "\(name): sample \(index), the rows were \(moved) pt under where they rest, "
                    + "not a slot lower: they sprang back under the wheel (or the search field went); samples \(during); \(after)")
            }
            // At rest in the slot by the last sample, not held further down.
            XCTAssertLessThan(during.last ?? 0, 75, "\(name): the rows were still \(during.last ?? 0) pt down; samples \(during)")
        }
        XCTAssertTrue(ended, "\(name): the refresh never ended; \(after)")
        XCTAssertTrue(back, "\(name): the rows did not come back where they rest (\(row.frame.minY), rest \(rest)); \(after)")

        XCTAssertEqual(after.began - before.began, 1, "\(name): one pull started \(after.began - before.began) refreshes; \(after)")
        XCTAssertGreaterThan(after.wheelFrames, 20, "\(name): the wheel's frames were not read; \(after)")
        XCTAssertEqual(after.overlapFrames, 0, "\(name): the wheel drew over the first row in \(after.overlapFrames) frames "
            + "(closest \(after.minClearance) pt); \(after)")
        XCTAssertGreaterThanOrEqual(after.minClearance, 0, "\(name): the wheel reached \(-after.minClearance) pt over the first row; \(after)")
        // From the lift (the trace's last `L` before its `E`): Mail's 0.7 s hold at least. A read longer than
        // the deadline (every case but the instant read: its `fetch` seconds end about `fetch - 1.5` s after
        // the lift) is ended by the deadline (the trace's `D`), not by the read. The bound allows the deadline
        // 1.5 s late: the UI test's own reads of the app hold its main actor on a loaded host (2.93 s on
        // aws-m4pro-8 on 2026-12-06; 2.0 to 2.1 s on an idle one); #75220's control ended a 6 s read 4.98 s
        // after the lift, and never ended one that never answers.
        let liftToEnd = after.liftToEndMs
        XCTAssertGreaterThanOrEqual(liftToEnd, 650, "\(name): the refresh ended \(liftToEnd) ms after the lift, before Mail's hold; \(after)")
        XCTAssertLessThanOrEqual(liftToEnd, 3_500, "\(name): the wheel turned \(liftToEnd) ms after the lift, past the 2 s deadline; \(after)")
        if fetch > 3 {
            XCTAssertTrue(after.endedByDeadline, "\(name): a \(fetch) s read ended the refresh, not the 2 s deadline; \(after)")
        }
        if fetch == 0 {
            // Mail's hold: the finger lifts at least 0.25 s after the arm, then 0.7 s at rest.
            XCTAssertGreaterThanOrEqual(after.lastTurnMs, 900, "\(name): an instant read flicked the wheel (\(after.lastTurnMs) ms); \(after)")
        }
        if fetch > 60 {
            XCTAssertLessThan(after.lastTurnMs, 10_000, "\(name): the wheel waited for a read that never answered; \(after)")
        }
        XCTAssertLessThan(abs(offRest()), 2, "\(name): the rows did not go back where they rest")
        for (index, moved) in afterwards.enumerated() where abs(moved) >= 2 {
            XCTFail("\(name): after the refresh, sample \(index) had the rows \(moved) pt from where they rest: the slot opened "
                + "again with no pull; samples \(afterwards); \(after)")
            break
        }
        XCTAssertEqual(ledger(app).began - before.began, 1, "\(name): a refresh started again with no pull; \(ledger(app))")
    }

    // MARK: Readout

    struct Ledger: CustomStringConvertible {
        var raw: String
        var values: [String: Int] = [:]
        var description: String { "ledger: \(raw)" }
        var began: Int { values["began"] ?? 0 }
        var ended: Int { values["ended"] ?? 0 }
        var lastTurnMs: Int { values["lastTurnMs"] ?? -1 }
        var wheelFrames: Int { values["wheelFrames"] ?? 0 }
        var overlapFrames: Int { values["overlapFrames"] ?? -1 }
        var minClearance: Int { values["minClearance"] ?? -999 }
        /// From the finger's lift to the refresh's end, in ms: the trace's last `L` step before its `E`
        /// (`STEP,tMS,...`, the times from the refresh's start); -1 without them.
        var liftToEndMs: Int {
            guard let trace = raw.components(separatedBy: " trace=").last?.components(separatedBy: " | ").first else { return -1 }
            var lift: Int?
            for step in trace.split(separator: ";") {
                let fields = step.split(separator: ",")
                guard let head = fields.first, fields.count > 1, fields[1].hasPrefix("t"), let t = Int(fields[1].dropFirst()) else { continue }
                if head.hasPrefix("L"), t < 100_000 { lift = t }
                if head == "E", let lift { return t - lift }
            }
            return -1
        }

        /// The trace has the deadline's step (`D`): the refresh ended at ``ListPullToRefresh/longestHoldAfterLift``.
        var endedByDeadline: Bool {
            guard let trace = raw.components(separatedBy: " trace=").last?.components(separatedBy: " | ").first else { return false }
            return trace.split(separator: ";").contains { $0.split(separator: ",").first == "D" }
        }

        init(_ raw: String) {
            self.raw = raw
            for part in raw.split(separator: " ") {
                let pair = part.split(separator: "=")
                if pair.count == 2, let value = Int(pair[1]) { values[String(pair[0])] = value }
            }
        }
    }

    @MainActor
    private func ledger(_ app: XCUIApplication) -> Ledger {
        let element = app.descendants(matching: .any)["refresh.ledger"]
        return Ledger(element.exists ? (element.value as? String ?? "") : "")
    }

    /// The room the top connection toast takes above the rows now: its capsule and 8 pt above and below
    /// (`BannerHost`), none without one.
    @MainActor
    private func bannerRoom(_ app: XCUIApplication) -> CGFloat {
        let banner = app.descendants(matching: .any).matching(identifier: "connection.banner").firstMatch
        return banner.exists ? banner.frame.height + 16 : 0
    }

    /// Home's pull probe: whether the refresh's read is still out (nil without the readout).
    @MainActor
    private func homeReading(_ app: XCUIApplication) -> Bool? {
        let element = app.descendants(matching: .any)["list.pullToRefresh.readout"]
        guard element.exists, let value = element.value as? String else { return nil }
        if value.contains("reading=true") { return true }
        return value.contains("reading=false") ? false : nil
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

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
