import CoreFoundation
import XCTest

/// FEED-15 (Aziz 2026-11-24, iPhone 16 Plus, 84 live Codex workspaces: "When a new feed row comes in as
/// I scroll there's a viewport shift"): while the reader drags, flings or rests away from the top,
/// rows arriving above never move the row being read. The app's DEBUG `FeedShiftProbe`
/// (`CMUX_MOBILE_FEED_SHIFT_PROBE=1`) reads the row being read every display frame against the scroll's
/// own movement, as PagedListStressUITests' shift bar: at most 0.5 pt in every frame, no shifted frame.
///
/// Each case names the mechanism it catches, so a failure says which fired:
/// - `Drag`, `Fling`: rows applied while UIKit moves the offset (a correction the gesture or the
///   deceleration undoes).
/// - `RestOffTop`: the apply-with-anchor at rest (a control: it held before the fix too).
/// - `RestJustBelowTop`: the old 60 pt "at top" band, where no anchor was kept. The list is placed
///   12 pt below the top by the probe (`CMUX_MOBILE_FEED_SHIFT_PLACE`): the short held drag that
///   placed it read as a hold on a row and opened it (green-43, feed15-red-7: "No matches found for Table").
/// - `HeaderOffTop`: a header re-measure off the top with no anchor (a refresh error comes and goes).
/// - `FingerResting`: a finger on the glass, not moving (tracking, offset still) while rows arrive
///   (a control: with no pan nothing undoes a correction, so it passes on 517b1e7f too).
/// - `RestAfterFling`: Aziz's recording (109.59 s: the pill went 102 -> 103 and every row moved down
///   one row, the list still): slow flings, and a row arrives as each deceleration's tail begins
///   (`CMUX_MOBILE_FEED_SHIFT_ARRIVE=tail`), when the list looks at rest but UIKit still moves it. It
///   fails on the probe's `rest=` count: rows that moved while the list looked still.
/// - `CreepingFinger`: a finger that comes down, rests 0.1 s and creeps, with a row arriving while it
///   has moved under 20 pt (resting, or as its pan begins)
///   (`CMUX_MOBILE_FEED_SHIFT_ARRIVE=touch`).
/// - `SettleFrame`: rows arriving as a deceleration ends, or just after (the settle frame): what
///   waited applies with its restore in one pass, never a frame with the rows shown before it.
/// - `HeaderDuringDrag`: the header changes height (a refresh error comes and goes every 0.5 s) while
///   the finger drags and while the list flings, mid-list.
/// - `OnScreenResize` (a guard, SH-11 rule b): Show more on a row below the first visible one, then
///   Show less when it is on screen. That row and the rows below it may move; the first row, above it,
///   may not. The case checks the row opened (green 16938677 tapped one, and the table's 140 pt
///   estimates moved the first row 110 pt; its second tap then found no button bound by index).
///
/// Not tested: an open ask resolving while it is the reader's anchor row (the next visible row must
/// stay within 0.5 pt); the rig has no way to answer an ask on screen yet.
///
/// Two loads: `feed-live` (the rig's 3 changes a second, one row in four) and `pressure84` (12 a
/// second: three rows a second, the rate of 84 workspaces with a row each about every 30 s).
/// Each case attaches the probe's reading with its notes (the last shifted frames and offsets set
/// while UIKit moved the list) and the list's trace (held, released, restore lines).
final class FeedArrivalShiftUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testDragFeedLive() { run(.drag, liveHz: 3, knownRedCeiling: 5) }
    @MainActor func testDragPressure84() { run(.drag, liveHz: 12, knownRedCeiling: 5) }
    @MainActor func testFlingFeedLive() { run(.fling, liveHz: 3) }
    @MainActor func testFlingPressure84() { run(.fling, liveHz: 12) }
    @MainActor func testRestOffTopFeedLive() { run(.restOffTop, liveHz: 3) }
    @MainActor func testRestOffTopPressure84() { run(.restOffTop, liveHz: 12) }
    @MainActor func testRestJustBelowTopPressure84() { run(.restJustBelowTop, liveHz: 12) }
    @MainActor func testHeaderOffTopFeedLive() { run(.headerOffTop, liveHz: 3) }
    @MainActor func testFingerRestingPressure84() { run(.fingerResting, liveHz: 12) }
    @MainActor func testRestAfterFlingPressure84() { run(.restAfterFling, liveHz: 12, knownRedCeiling: 200) }
    @MainActor func testCreepingFingerPressure84() { run(.creepingFinger, liveHz: 12, knownRedCeiling: 7.5) }
    @MainActor func testSettleFramePressure84() { run(.settleFrame, liveHz: 12) }
    @MainActor func testHeaderDuringDragFeedLive() { run(.headerDuringDrag, liveHz: 3, knownRedCeiling: 5) }
    @MainActor func testOnScreenResizeGuard() { run(.onScreenResize, liveHz: 0) }

    enum Case: String {
        case drag = "Drag (rows applied while the finger moves the list)"
        case fling = "Fling (rows applied while the list decelerates)"
        case restOffTop = "RestOffTop (apply with anchor at rest)"
        case restJustBelowTop = "RestJustBelowTop (the 60 pt at-top band, no anchor)"
        case headerOffTop = "HeaderOffTop (header re-measure off the top, no anchor)"
        case fingerResting = "FingerResting (a finger on the glass, not moving, while rows arrive)"
        case restAfterFling = "RestAfterFling (a row arrives as a fling settles, the list looking at rest)"
        case creepingFinger = "CreepingFinger (a finger rests, then creeps, while rows arrive)"
        case settleFrame = "SettleFrame (rows arriving as a deceleration ends)"
        case headerDuringDrag = "HeaderDuringDrag (the header changes height while the finger drags and the list flings)"
        case onScreenResize = "OnScreenResize guard (Show more below the first row: the first row stays)"
    }

    /// The app's load and measure start on this Darwin notification (FeedShiftProbe.startSignal),
    /// posted once the list is placed. Placing runs with no load: XCUITest waits for the app to go
    /// idle before each action, and a running load never lets it (feed15-red-2 c4876285 took 40-118 s
    /// to place the list). The measured gestures then run under load, driven as PagedLabDriver drives
    /// PagedListStressUITests' drags under inserts on the same fleet: XCUICoordinate
    /// press-and-drag for a held drag, swipeUp for a fling.
    static let startSignal = "dev.cmux.mobile.feed-shift.start"

    /// The 5 cases still red after #70023, fixed forward in cmux#72334. Only their shift checks are expected to
    /// fail, and not strictly (a fixed case passes): the setup checks still fail them, and the other 9 cases guard
    /// as before. Drop a case's mark with its fix.
    ///
    /// Each mark has a hard ceiling outside it (`knownRedCeiling`, the largest shift in one frame), so a slide back
    /// toward base still fails (#70023 r3 M3). Worst readings with FEED-15's code (green26, green27; at 6aedbb8d
    /// RestAfterFling passed) against base (ad03836c), and the ceiling picked:
    ///
    /// | Case | FEED-15 worst | Base | Ceiling |
    /// | --- | --- | --- | --- |
    /// | RestAfterFling pressure84 | 182.67 | 223.67 | 200 (2x would pass base) |
    /// | CreepingFinger pressure84 | 3.67 (1.67) | 525.67 | 7.5 (2x) |
    /// | Drag feed-live | 2.33 (0.67) | 420.67 | 5 (2x, at least 5) |
    /// | Drag pressure84 | 0.67 | 480.67 | 5 (at least 5) |
    /// | HeaderDuringDrag feed-live | 0.67 | 319.33 | 5 (at least 5) |
    ///
    /// At least 5 pt: one case read 0.67 on one run and 2.33 on the next (Drag feed-live), so 2x a 0.67 reading
    /// fails a normal run.
    static let knownRedIssue = "https://github.com/manaflow-ai/cmux/issues/72334"

    @MainActor
    /// `knownRedCeiling`: a known red (``knownRedIssue``): its shift checks are expected to fail, and its largest
    /// shift in one frame must stay at or under this many points.
    private func run(_ which: Case, liveHz: Int, knownRedCeiling: Double? = nil) {
        let load = liveHz >= 12 ? "pressure84" : liveHz > 0 ? "feed-live" : "no-load"
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "300"
        if liveHz > 0 { app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_LIVE"] = String(liveHz) }
        app.launchEnvironment["CMUX_MOBILE_FEED_SHIFT_PROBE"] = "1"
        if which == .headerOffTop { app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_HEADER"] = "1.5" }
        if which == .headerDuringDrag { app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_HEADER"] = "0.5" }
        if which == .restJustBelowTop { app.launchEnvironment["CMUX_MOBILE_FEED_SHIFT_PLACE"] = "12" }
        if which == .restAfterFling { app.launchEnvironment["CMUX_MOBILE_FEED_SHIFT_ARRIVE"] = "tail" }
        if which == .creepingFinger { app.launchEnvironment["CMUX_MOBILE_FEED_SHIFT_ARRIVE"] = "touch" }
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on", "-cmux-mobile-no-restore"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        _ = feedChipsAfterSetup(app)
        // Finished: only the rig's finished events, newest first, so its new rows land on top, above the reader.
        app.buttons["Finished"].firstMatch.tap()
        let list = app.tables["feed.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 20), "\(which.rawValue): no Feed list")

        // Placing the list, before the load starts. RestJustBelowTop: the probe places it when the signal comes.
        if which != .restJustBelowTop {
            for _ in 0..<4 { app.swipeUp(velocity: .fast) }
        }
        // OnScreenResize needs a Show more below the first row on screen: four swipes land in different
        // places (green 3e646d74 found none), so it scrolls on until one shows. It steps by 160 pt drags held
        // at their end (no fling), shorter than any row, so every row comes second on screen on the way: on
        // this tree's exact heights, eight slow swipes kept a Show more row first on screen each time they
        // stopped (rows 8 to 32, three runs of three found none).
        var resized: String?
        if which == .onScreenResize {
            resized = Self.rowWithShowMoreBelowFirstRow(app, list)
            for _ in 0..<24 where resized == nil {
                let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -160)),
                           withVelocity: XCUIGestureVelocity(400), thenHoldForDuration: 0.3)
                resized = Self.rowWithShowMoreBelowFirstRow(app, list)
            }
        }
        // Placed: the load and the measure start, and the case's motion runs under them.
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(Self.startSignal as CFString), nil, nil, true)
        Thread.sleep(forTimeInterval: 1)
        switch which {
        case .drag:
            for _ in 0..<4 {
                let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -300)),
                           withVelocity: XCUIGestureVelocity(120), thenHoldForDuration: 0.4)
            }
        case .fling:
            for _ in 0..<4 {
                app.swipeUp(velocity: .fast)
                Thread.sleep(forTimeInterval: 1.2)
            }
        case .fingerResting:
            // Down and still for 8 s on an event row's avatar, where neither a hold nor a lift acts: no
            // text to select (InPlaceTextSelection begins only over a label), no link (its menu), and the
            // header's tap, which opens the row, starts 68 pt in. Rows move only up and down, so a row
            // moving under the finger never brings the header or the body (whose tap opens the row) under
            // it. At the list's middle the hold landed on body text: where the reader moved under the
            // finger the hold failed, the lift was a tap on the body, and the row opened (base 41e1c138,
            // mutant 7ca1839f: the Feed left the screen and the reading with it).
            guard let avatar = Self.restingPoint(app, list) else {
                return XCTFail("\(which.rawValue) [\(load)]: setup: no event row's avatar on screen to rest the finger on")
            }
            avatar.press(forDuration: 8)
        case .restAfterFling:
            // Slow flings, each left to come to rest: the probe adds a row when the deceleration slows
            // under half a point a frame, so the pill's count rises while the list looks at rest.
            for _ in 0..<5 {
                app.swipeUp(velocity: .slow)
                Thread.sleep(forTimeInterval: 3)
            }
        case .creepingFinger:
            // Down for 0.1 s, then creeping 120 pt at 120 pt/s, and held: the probe adds a row while the
            // finger has moved under 20 pt (resting, then as its pan begins), and the load adds more while
            // it creeps. A slower start held the finger still long enough (0.45 s, InPlaceTextSelection)
            // to select the row's text, and its lift opened the row (green 3e646d74: "Tab closed").
            for _ in 0..<4 {
                let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -120)),
                           withVelocity: XCUIGestureVelocity(120), thenHoldForDuration: 0.6)
                Thread.sleep(forTimeInterval: 0.6)
            }
        case .settleFrame:
            // Short slow flings that come to rest every 0.7 s, under three rows a second: arrivals
            // land in and just after the frame each deceleration ends.
            for _ in 0..<10 {
                app.swipeUp(velocity: .slow)
                Thread.sleep(forTimeInterval: 0.7)
            }
        case .headerDuringDrag:
            for _ in 0..<3 {
                let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -300)),
                           withVelocity: XCUIGestureVelocity(120), thenHoldForDuration: 0.4)
            }
            for _ in 0..<3 {
                app.swipeUp(velocity: .fast)
                Thread.sleep(forTimeInterval: 1.2)
            }
        case .onScreenResize:
            // A row below the first visible one, its Show more on screen: bound by the row's identifier
            // and the button's, which stay when its title turns to Show less (bound by its title, the
            // second tap found no button: green 16938677).
            guard let resized else {
                return XCTFail("\(which.rawValue): no Show more below the first row on screen")
            }
            let row = list.cells[resized]
            let toggle = row.buttons["feed.row.showMore"]
            let folded = row.frame.height
            toggle.tap()
            Thread.sleep(forTimeInterval: 3)
            XCTAssertGreaterThan(row.frame.height, folded + 20, "\(which.rawValue): Show more did not open \(resized) (\(folded) pt)")
            XCTAssertEqual(toggle.label, "Show less", "\(which.rawValue): \(resized) shows no Show less once open")
            // Show less only when it is on screen: a tap on one below the screen scrolls the list to it.
            if toggle.isHittable {
                toggle.tap()
                Thread.sleep(forTimeInterval: 3)
                XCTAssertLessThan(abs(row.frame.height - folded), 1, "\(which.rawValue): Show less did not fold \(resized) back")
            }
        case .restOffTop, .restJustBelowTop, .headerOffTop:
            Thread.sleep(forTimeInterval: 10)
        }
        // At rest: what waited applies (FEED-15), and the measure sees it.
        Thread.sleep(forTimeInterval: 3)
        // The case's gestures never leave the Feed: if they did, the reading went with it, and that is the
        // harness failing, never the reader moving (a setup failure, named as one, with what shows instead).
        guard list.exists, app.navigationBars["Feed"].exists else {
            let bars = app.navigationBars.allElementsBoundByIndex.map { $0.identifier.isEmpty ? $0.label : $0.identifier }
            return XCTFail("\(which.rawValue) [\(load)]: setup: the case left the Feed, so nothing was measured (navigation bars \(bars), "
                + "\(app.menus.count) menus, \(app.alerts.count) alerts, Feed list shown: \(list.exists))")
        }
        let reading = list.label
        let note = XCTAttachment(string: "\(which.rawValue), load \(load) (\(liveHz) changes/s): \(reading)")
        note.name = "feed15-\(load)-\(String(describing: which))"
        note.lifetime = .keepAlways
        add(note)
        let trace = XCTAttachment(string: (list.value as? String) ?? "")
        trace.name = "feed15-\(load)-\(String(describing: which))-trace"
        trace.lifetime = .keepAlways
        add(trace)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "feed15-\(load)-\(String(describing: which))-end"
        shot.lifetime = .keepAlways
        add(shot)
        let samples = Self.number("samples", in: reading)
        let shifted = Self.number("shifted", in: reading)
        let maxShift = Self.number("max", in: reading)
        let arrivals = Self.number("arrivals", in: reading)
        let rest = Self.number("rest", in: reading)
        let arrived = Self.number("arrived", in: reading)
        XCTAssertGreaterThan(samples, 30, "\(which.rawValue) [\(load)]: the shift measure judged \(samples) frames: \(reading)")
        if liveHz > 0 { XCTAssertGreaterThan(arrivals, 0, "\(which.rawValue) [\(load)]: no row arrived: \(reading)") }
        if which == .restJustBelowTop {
            // The case is rows arriving while the list rests 12 pt below the top: they must arrive, and
            // the list must be judged there (aee7db2c: an arrival put the list at the top, 40 frames, 2 arrivals).
            XCTAssertGreaterThanOrEqual(arrivals, 10, "\(which.rawValue) [\(load)]: only \(Int(arrivals)) rows arrived below the top: \(reading)")
            XCTAssertGreaterThanOrEqual(samples, 300, "\(which.rawValue) [\(load)]: only \(Int(samples)) frames judged below the top: \(reading)")
        }
        if which == .restAfterFling || which == .creepingFinger {
            XCTAssertGreaterThan(arrived, 0, "\(which.rawValue) [\(load)]: the probe never reached the case's moment (no row asked for): \(reading)")
        }
        func shiftChecks() {
            if which == .restAfterFling {
                XCTAssertEqual(rest, 0, "FEED-15 \(which.rawValue) [\(load)]: rows moved in \(Int(rest)) frames while the list looked at rest (the recording's jump at 109.59 s): \(reading)")
            }
            XCTAssertTrue(maxShift <= 0.5 && shifted == 0,
                          "FEED-15 \(which.rawValue) [\(load)]: the row being read moved \(maxShift) pt in a frame the scroll does not explain, \(Int(shifted)) shifted frames: \(reading)")
        }
        if let ceiling = knownRedCeiling {
            // Outside the mark: a known red that slides back toward base's 223 to 526 pt still fails.
            XCTAssertLessThanOrEqual(maxShift, ceiling,
                                     "FEED-15 \(which.rawValue) [\(load)]: a known red (\(Self.knownRedIssue)) went past its ceiling: the row being read moved \(maxShift) pt, ceiling \(ceiling) pt: \(reading)")
            XCTExpectFailure("FEED-15 known red, fixed forward in \(Self.knownRedIssue)", options: .nonStrict()) { shiftChecks() }
        } else {
            shiftChecks()
        }
    }

    /// The middle of the avatar of the event row nearest the middle of the screen, (36, 32) in the row
    /// (FeedRowLayout: a 40 pt avatar 16 pt in and 12 pt down), from one snapshot of the list. Event rows
    /// only (`feed.row.`): a stack's fold line is a button the whole row wide.
    @MainActor
    static func restingPoint(_ app: XCUIApplication, _ list: XCUIElement) -> XCUICoordinate? {
        guard let tree = try? list.snapshot() else { return nil }
        let bar = app.navigationBars.firstMatch
        let tabs = app.tabBars.firstMatch
        let top = bar.exists ? bar.frame.maxY : tree.frame.minY
        let bottom = tabs.exists ? tabs.frame.minY : tree.frame.maxY
        let middle = (top + bottom) / 2
        let rows = tree.children.filter {
            $0.elementType == .cell && $0.identifier.hasPrefix("feed.row.") && $0.frame.minY >= top + 8 && $0.frame.minY + 64 <= bottom - 8
        }
        guard let row = rows.min(by: { abs($0.frame.minY - middle) < abs($1.frame.minY - middle) }) else { return nil }
        return list.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: row.frame.minX + 36 - tree.frame.minX, dy: row.frame.minY + 32 - tree.frame.minY))
    }

    /// The identifier of a row below the first row on screen whose Show more is on screen, if any,
    /// read from one snapshot of the list: a query per button took about a minute over 300 rows
    /// (green 16938677). On screen is between the navigation bar and the tab bar.
    @MainActor
    static func rowWithShowMoreBelowFirstRow(_ app: XCUIApplication, _ list: XCUIElement) -> String? {
        guard let tree = try? list.snapshot() else { return nil }
        let bar = app.navigationBars.firstMatch
        let tabs = app.tabBars.firstMatch
        let top = bar.exists ? bar.frame.maxY : tree.frame.minY
        let bottom = tabs.exists ? tabs.frame.minY : tree.frame.maxY - 120
        let rows = tree.children.filter { $0.elementType == .cell && $0.identifier.hasPrefix("feed.row.") }
        guard let first = rows.filter({ $0.frame.minY >= top - 0.5 && $0.frame.minY < bottom })
            .min(by: { $0.frame.minY < $1.frame.minY }) else { return nil }
        func showMore(in node: XCUIElementSnapshot) -> XCUIElementSnapshot? {
            if node.elementType == .button, node.identifier == "feed.row.showMore", node.label == "Show more" { return node }
            for child in node.children { if let found = showMore(in: child) { return found } }
            return nil
        }
        return rows.filter { $0.frame.minY >= first.frame.maxY - 0.5 }
            .sorted { $0.frame.minY < $1.frame.minY }
            .first { row in showMore(in: row).map { $0.frame.minY > top && $0.frame.maxY < bottom } ?? false }?
            .identifier
    }

    /// `name=value` from the probe's reading.
    static func number(_ name: String, in reading: String) -> Double {
        guard let range = reading.range(of: "\(name)=") else { return -1 }
        let rest = reading[range.upperBound...]
        return Double(rest.prefix { "0123456789.".contains($0) }) ?? -1
    }
}
