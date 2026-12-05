import XCTest

/// The Workspaces list under a busy Mac while someone scrolls it (gap audit A, SH-6 for Workspaces,
/// which is its own collection view, not PagedList): every direction (`down` into the list, `up` back
/// toward its top from deep in it) × scroll speed (`slow` held drags, `medium` short flings, `fast`
/// flings). The Mac is the list rig's flood through the real live path (`LiveFloodRig`): 8 working
/// agents whose titles change 3 times a second each, an agent report every tick, a new workspace
/// every second (at the top), and agent 1 going into Needs You and back every 2 s.
///
/// After the gestures each case rests with a finger held on the list, then with no finger, while
/// rows keep arriving above the row being read. The app's `ListReaderWatch` (the rig's
/// `CMUX_MOBILE_LIST_READER_WATCH=1`) checks every display frame, at rest and under a dragging or
/// resting finger (not while UIKit coasts, bounces or changes the inset), that the row being read
/// moved on screen exactly as the finger moved it. A case fails when it moved more than half a
/// point otherwise in any frame (acceptance SB, the viewport principle), when it measured fewer
/// than 30 frames in all or under the finger, or when nothing changed above the reader. Each case
/// keeps its counts as a `WSSTRESS-<direction>-<speed>` line and an attachment.
///
/// The `Live` cases run the same with the DEV switch `workspaces.liveStructure` on (I40 P1b): no
/// reorder waits for the scroll to rest (the list's `held=` count stays 0), every structure change
/// animates, and the row being read still moves only with the finger.
///
/// `testAwayAndBack` is the improve loop's tour under 500 busy agents (545 rows): deep in the list,
/// the person leaves for another tab and comes back, then opens a workspace and goes back, while
/// rows keep arriving above the one being read. The row being read is where they left it (the
/// tour saw it move 61.3 pt on 44c957c0: the list kept it in place only while in the window).
///
/// `testLandingsLive` lands a finger on the list again and again while live structure changes
/// animate (a short drag, then a rest, 24 times). With the list's offset animated beside the cells'
/// own animations, a finger landing dropped the list's animation, or a change mid-animation stacked
/// it out of step with the cells', and the row being read was drawn up to 57 pt from its place
/// (2026-12-04, the P1b diag runs); the live list now animates only the rows that move on screen.
///
/// `testAzizPace` and `testAzizPaceLive` fling the list as Aziz does (his screen recording of
/// 2026-12-03 20:47): bursts of 3 to 6 flings about 0.3 s apart (3-4 a second), with the list
/// moving at a median 2,100 pt/s and peaks of 4,000-7,500 pt/s, down into the list and back up,
/// over 545 workspaces under a busy Mac (40 working agents). XCUITest's own swipes wait for the app
/// to be idle between gestures, which a busy list never is (about one fling every 3 s), so each
/// fling is a synthesized touch (`AzizFlings`) played at its own time. The app's watch counts the
/// pace it saw (flings a second, the list's and the finger's speeds), the frames it missed while the
/// list moved (`ListFramePace`: hitch ms a second, frozen runs while coasting) and what each long
/// main-thread turn spent its time on, beside the reader's shifts.
final class WorkspacesStressUITests: XCTestCase {
    override func setUp() {
        // Every case is measured and recorded, also after an assertion fails.
        continueAfterFailure = true
    }

    @MainActor func testDownSlow() { stress("down", .slow) }
    @MainActor func testDownMedium() { stress("down", .medium) }
    @MainActor func testDownFast() { stress("down", .fast) }
    @MainActor func testUpSlow() { stress("up", .slow) }
    @MainActor func testUpMedium() { stress("up", .medium) }
    @MainActor func testUpFast() { stress("up", .fast) }
    @MainActor func testDownSlowLive() { stress("down", .slow, live: true) }
    @MainActor func testDownMediumLive() { stress("down", .medium, live: true) }
    @MainActor func testDownFastLive() { stress("down", .fast, live: true) }
    @MainActor func testUpSlowLive() { stress("up", .slow, live: true) }
    @MainActor func testUpMediumLive() { stress("up", .medium, live: true) }
    @MainActor func testUpFastLive() { stress("up", .fast, live: true) }
    @MainActor func testAwayAndBack() { awayAndBack() }
    @MainActor func testAwayAndBackLive() { awayAndBack(live: true) }
    @MainActor func testLandingsLive() { landings(live: true) }
    @MainActor func testAzizPace() { azizPace(live: false) }
    @MainActor func testAzizPaceLive() { azizPace(live: true) }

    enum Speed: String {
        case slow, medium, fast
    }

    /// The watch's counts: frames measured, frames the reader moved in, the largest move, and frames
    /// in which the rows above the reader changed.
    struct Reading {
        var samples = 0, dragged = 0, shifted = 0, above = 0
        var maxShift: Double = 0
        let raw: String

        init(_ label: String) {
            raw = label
            for part in label.split(separator: " ") {
                let pair = part.split(separator: "=")
                guard pair.count == 2 else { continue }
                switch pair[0] {
                case "samples": samples = Int(pair[1]) ?? 0
                case "dragged": dragged = Int(pair[1]) ?? 0
                case "shifted": shifted = Int(pair[1]) ?? 0
                case "above": above = Int(pair[1]) ?? 0
                case "maxShift": maxShift = Double(pair[1]) ?? 0
                default: break
                }
            }
        }
    }

    @MainActor
    /// `agents` working agents over `rows` workspaces, titles changing `titleHz` a second each, a new
    /// workspace every `addSeconds`.
    private func launch(agents: Int = 8, rows: Int = 120, titleHz: Int = 3, addSeconds: Int = 1, live: Bool = false) -> (XCUIApplication, XCUIElement, XCUIElement) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        if live { app.launchEnvironment["CMUX_MOBILE_LIST_LIVE_STRUCTURE"] = "1" }
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_SCREEN"] = "workspaces"
        app.launchEnvironment["CMUX_MOBILE_LIST_PASSES"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_SETTLE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_READER_WATCH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD"] = "\(agents)"
        app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_ROWS"] = "\(rows)"
        app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_TITLE_HZ"] = "\(titleHz)"
        app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_ADD_SECONDS"] = "\(addSeconds)"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"]
        app.launch()
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 5) { app.buttons["Manaflow"].tap() }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 40), "the Workspaces list\n\(app.debugDescription)")
        let watch = app.descendants(matching: .any)["list.reader.watch"].firstMatch
        XCTAssertTrue(watch.waitForExistence(timeout: 20), "the rig's reader watch\n\(app.debugDescription)")
        return (app, list, watch)
    }

    /// One gesture: `deeper` reads further down the list (content moves up).
    @MainActor
    private func scroll(_ list: XCUIElement, deeper: Bool, speed: Speed) {
        switch speed {
        case .fast:
            if deeper { list.swipeUp(velocity: .fast) } else { list.swipeDown(velocity: .fast) }
        case .medium:
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: deeper ? 0.75 : 0.3))
            start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: deeper ? -320 : 320)),
                        withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0)
        case .slow:
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: deeper ? 0.75 : 0.3))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: deeper ? -260 : 260)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }

    @MainActor
    private func read(_ watch: XCUIElement) -> Reading { Reading(watch.label) }

    /// Waits until the watch has measured `frames` more frames and seen the rows above the reader
    /// change `changes` more times (the Mac adds a row a second), or `timeout`: whether it did.
    @MainActor
    private func rest(_ watch: XCUIElement, frames: Int, changes: Int, timeout: TimeInterval) -> Bool {
        let start = read(watch)
        let enough = NSPredicate { _, _ in
            let now = self.read(watch)
            return now.samples >= start.samples + frames && now.above >= start.above + changes
        }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: enough, object: nil)], timeout: timeout) == .completed
    }

    @MainActor
    private func stress(_ direction: String, _ speed: Speed, live: Bool = false) {
        let (app, list, watch) = launch(live: live)
        defer { app.terminate() }
        let name = "WSSTRESS-\(direction)-\(speed.rawValue)" + (live ? "-live" : "")
        let gestures = speed == .slow ? 10 : 6
        for _ in 0..<gestures { scroll(list, deeper: true, speed: speed) }
        if direction == "up" {
            for _ in 0..<(gestures / 2) { scroll(list, deeper: false, speed: speed) }
        }
        let moving = read(watch)
        // A finger resting on the list (a short drag, then held): a pan holds the touch, so no row's
        // press or menu takes it.
        let hold = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        hold.press(forDuration: 0.05, thenDragTo: hold.withOffset(CGVector(dx: 0, dy: -24)), withVelocity: .slow,
                   thenHoldForDuration: 4)
        let held = read(watch)
        // No finger: rows keep arriving above the reader.
        let rested = rest(watch, frames: 120, changes: 3, timeout: 20)
        let reading = read(watch)
        edgeShot(app, "\(name)-rested")
        // The list's own counts (DEBUG): reorders held for rest, applied at rest, applied mid-scroll.
        let listCounts = (list.value as? String) ?? ""
        let line = "{\"direction\":\"\(direction)\",\"speed\":\"\(speed.rawValue)\",\"samples\":\(reading.samples),\"dragged\":\(reading.dragged),"
            + "\"shifted\":\(reading.shifted),\"maxShift\":\(reading.maxShift),\"above\":\(reading.above),"
            + "\"afterGestures\":\"\(moving.raw)\",\"afterHold\":\"\(held.raw)\",\"live\":\(live),\"list\":\"\(listCounts)\"}"
        edgeNote(line, name)
        print("WORKSPACES \(name) \(line)")
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app stopped")
        XCTAssertTrue(rested, "\(name): at rest, the watch did not see 120 frames and 3 changes above the reader in 20 s (\(reading.raw))")
        XCTAssertGreaterThanOrEqual(reading.samples, 30, "\(name): the watch measured \(reading.samples) frames (\(reading.raw))")
        XCTAssertGreaterThanOrEqual(reading.dragged, 30, "\(name): the watch measured \(reading.dragged) frames under the finger (\(reading.raw))")
        XCTAssertGreaterThanOrEqual(held.dragged - moving.dragged, 30,
                                    "\(name): the watch measured \(held.dragged - moving.dragged) frames under the resting finger (\(held.raw))")
        XCTAssertGreaterThan(reading.above, 0, "\(name): nothing changed above the row being read (\(reading.raw))")
        XCTAssertLessThanOrEqual(reading.maxShift, 0.5,
                                 "\(name): the row being read moved \(reading.maxShift) pt more than the finger moved it (\(reading.shifted) frames; \(reading.raw))")
        if live {
            // No holds: every reorder showed on the next frame, mid-scroll too.
            XCTAssertTrue(listCounts.hasPrefix("held=0 "), "\(name): live structure held a reorder for rest (\(listCounts))")
        }
    }

    /// Aziz's flings (`AzizFlings.session`, twice) over a busy Mac, then a resting finger and rest.
    @MainActor
    private func azizPace(live: Bool) {
        let (app, list, watch) = launch(agents: 40, rows: 545, titleHz: 2, addSeconds: 1, live: live)
        defer { app.terminate() }
        let name = "WSSTRESS-aziz-pace" + (live ? "-live" : "")
        _ = rest(watch, frames: 30, changes: 0, timeout: 10)
        let before = read(watch)
        let frame = list.frame
        let driven = AzizFlings.play(AzizFlings.session + AzizFlings.session, in: frame)
        let played = driven.map { $0.flings == $0.asked } ?? false
        // The last fling's coast.
        Thread.sleep(forTimeInterval: 2)
        if driven == nil {
            // No synthesized stream on this Xcode: XCUITest's swipes, at its own pace.
            for _ in 0..<6 { list.swipeUp(velocity: .fast) }
            for _ in 0..<3 { list.swipeDown(velocity: .fast) }
        }
        let moving = read(watch)
        edgeShot(app, "\(name)-after-flings")
        let hold = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        hold.press(forDuration: 0.05, thenDragTo: hold.withOffset(CGVector(dx: 0, dy: -24)), withVelocity: .slow,
                   thenHoldForDuration: 4)
        let held = read(watch)
        let rested = rest(watch, frames: 120, changes: 3, timeout: 20)
        let reading = read(watch)
        edgeShot(app, "\(name)-rested")
        let listCounts = (list.value as? String) ?? ""
        let line = "{\"case\":\"aziz-pace\",\"synthesized\":\(played),\"driver\":\"\(driven?.summary ?? "swipes")\",\"samples\":\(reading.samples),\"dragged\":\(reading.dragged),"
            + "\"shifted\":\(reading.shifted),\"maxShift\":\(reading.maxShift),\"above\":\(reading.above),\"live\":\(live),"
            + "\"before\":\"\(before.raw)\",\"afterFlings\":\"\(moving.raw)\",\"afterHold\":\"\(held.raw)\",\"raw\":\"\(reading.raw)\",\"list\":\"\(listCounts)\"}"
        edgeNote(line, name)
        print("WORKSPACES \(name) \(line)")
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app stopped")
        XCTAssertTrue(played, "\(name): the synthesized flings did not all play (\(driven?.summary ?? "XCUITest swipes stood in"))")
        // The list saw them: a pan began for most flings (one landing on a list still settling can
        // merge with the last).
        let seen = Int(moving.raw.components(separatedBy: " ").first { $0.hasPrefix("flings=") }?.dropFirst(7) ?? "") ?? 0
        if let driven { XCTAssertGreaterThanOrEqual(seen * 10, driven.flings * 8, "\(name): the list saw \(seen) of \(driven.flings) flings (\(moving.raw))") }
        XCTAssertTrue(rested, "\(name): at rest, the watch did not see 120 frames and 3 changes above the reader in 20 s (\(reading.raw))")
        XCTAssertLessThanOrEqual(reading.maxShift, 0.5,
                                 "\(name): the row being read moved \(reading.maxShift) pt more than the finger moved it (\(reading.shifted) frames; \(reading.raw))")
        if live {
            XCTAssertTrue(listCounts.hasPrefix("held=0 "), "\(name): live structure held a reorder for rest (\(listCounts))")
        }
    }

    /// Deep in the list, a finger lands again and again (`testLandingsLive`).
    @MainActor
    private func landings(live: Bool) {
        let (app, list, watch) = launch(live: live)
        defer { app.terminate() }
        let name = "WSSTRESS-landings" + (live ? "-live" : "")
        for _ in 0..<4 { list.swipeUp(velocity: .fast) }
        _ = rest(watch, frames: 30, changes: 0, timeout: 10)
        let start = read(watch)
        // A finger lands, drags 40 pt (down, then up), and rests on the list for 0.6 s: rows arrive
        // every second, so many landings come while a change animates.
        for landing in 0..<24 {
            let at = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            at.press(forDuration: 0.05, thenDragTo: at.withOffset(CGVector(dx: 0, dy: landing % 2 == 0 ? -40 : 40)),
                     withVelocity: .slow, thenHoldForDuration: 0.6)
        }
        let rested = rest(watch, frames: 60, changes: 1, timeout: 10)
        let reading = read(watch)
        edgeShot(app, "\(name)-rested")
        let line = "{\"case\":\"landings\",\"samples\":\(reading.samples),\"dragged\":\(reading.dragged),\"shifted\":\(reading.shifted),"
            + "\"maxShift\":\(reading.maxShift),\"above\":\(reading.above),\"live\":\(live),\"raw\":\"\(reading.raw)\"}"
        edgeNote(line, name)
        print("WORKSPACES \(name) \(line)")
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app stopped")
        XCTAssertTrue(rested, "\(name): at rest, the watch did not see 60 frames and a change above the reader in 10 s (\(reading.raw))")
        XCTAssertGreaterThanOrEqual(reading.dragged - start.dragged, 30, "\(name): the watch measured few frames under the finger (\(reading.raw))")
        XCTAssertGreaterThan(reading.above, start.above, "\(name): nothing changed above the row being read (\(reading.raw))")
        XCTAssertLessThanOrEqual(reading.maxShift, 0.5,
                                 "\(name): the row being read moved \(reading.maxShift) pt more than the finger moved it (\(reading.shifted) frames; \(reading.raw))")
    }

    /// Deep in the list under 500 busy agents: Home and back, then a workspace opened and back, a new
    /// workspace arriving at the top every 3 s throughout. The watch keeps measuring while the list is
    /// away (its laid-out rows against its offset), and again once it is back.
    @MainActor
    private func awayAndBack(live: Bool = false) {
        let (app, list, watch) = launch(agents: 500, rows: 545, titleHz: 1, addSeconds: 3, live: live)
        defer { app.terminate() }
        let name = "WSSTRESS-away-and-back" + (live ? "-live" : "")
        for _ in 0..<3 { list.swipeUp(velocity: .fast) }
        // Rest deep in the list until the watch has counted still frames there.
        _ = rest(watch, frames: 30, changes: 0, timeout: 10)
        let deep = read(watch)
        edgeShot(app, "\(name)-deep")
        let home = app.tabBars.buttons["Home"]
        XCTAssertTrue(home.waitForExistence(timeout: 5), "\(name): no Home tab\n\(app.debugDescription)")
        home.tap()
        // Away for two arrivals and more.
        Thread.sleep(forTimeInterval: 7)
        app.tabBars.buttons["Workspaces"].tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5), "\(name): the list did not come back")
        _ = rest(watch, frames: 30, changes: 0, timeout: 10)
        edgeShot(app, "\(name)-back-from-home")
        let afterTab = read(watch)
        let row = list.cells.element(boundBy: 3)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "\(name): no row to open")
        row.tap()
        Thread.sleep(forTimeInterval: 7)
        let nav = app.navigationBars.buttons.firstMatch
        if nav.exists, nav.isHittable {
            nav.tap()
        } else {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
        }
        XCTAssertTrue(list.waitForExistence(timeout: 5), "\(name): the list did not come back after the workspace")
        _ = rest(watch, frames: 60, changes: 0, timeout: 10)
        let reading = read(watch)
        edgeShot(app, "\(name)-back-from-workspace")
        let line = "{\"case\":\"away-and-back\",\"samples\":\(reading.samples),\"shifted\":\(reading.shifted),"
            + "\"maxShift\":\(reading.maxShift),\"above\":\(reading.above),\"deep\":\"\(deep.raw)\",\"afterTab\":\"\(afterTab.raw)\"}"
        edgeNote(line, name)
        print("WORKSPACES \(name) \(line)")
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app stopped")
        XCTAssertGreaterThan(reading.samples, deep.samples, "\(name): the watch measured nothing after coming back (\(reading.raw))")
        XCTAssertLessThanOrEqual(reading.maxShift, 0.5,
                                 "\(name): the row being read moved \(reading.maxShift) pt with no finger on the list (\(reading.shifted) frames; \(reading.raw))")
    }
}

/// Aziz's flings as synthesized touches (XCTest's `XCSynthesizedEventRecord` and
/// `XCPointerEventPath`, the event records its own gestures are made of; WebDriverAgent drives them
/// the same way), each played at its own time with no wait for an idle app between them. Each fling:
/// a touch lands, moves 220 pt in a straight line at its speed (a point every 1/120 s) and lifts at
/// once, which leaves the list coasting at about that speed.
@MainActor
enum AzizFlings {
    struct Burst {
        /// Deeper into the list (the finger moves up), else back toward its top.
        var deeper: Bool
        /// Seconds from one fling's touch to the next.
        var every: Double
        /// Each fling's finger speed (pt/s).
        var speeds: [Double]
        /// Seconds after the burst's last fling before the next burst.
        var pause: Double
    }

    /// His recording's bursts, in its order (flow2.json, gesture.py): 3 down, 6 down, 4 up,
    /// 3 up, 5 down, 3 up; 0.29-0.33 s between flings, 0.7-2.2 s between bursts. Finger speeds
    /// from 1,800 to 4,800 pt/s; a fling on a list still coasting the same way adds to its speed,
    /// which is how the list reached 4,000-7,500 pt/s in his hand.
    static let session: [Burst] = [
        Burst(deeper: true, every: 0.33, speeds: [2100, 2600, 3200], pause: 1.0),
        Burst(deeper: true, every: 0.30, speeds: [1800, 2400, 3000, 3600, 4200, 4800], pause: 0.7),
        Burst(deeper: false, every: 0.30, speeds: [2100, 3000, 3600, 4200], pause: 2.2),
        Burst(deeper: false, every: 0.29, speeds: [2400, 3600, 4000], pause: 1.2),
        Burst(deeper: true, every: 0.32, speeds: [2100, 2700, 3300, 3900, 4500], pause: 0.9),
        Burst(deeper: false, every: 0.30, speeds: [2400, 3300, 4200], pause: 1.5),
    ]

    /// What `play` did: the flings it played of those asked, its length, and how late the latest
    /// fling began against its time (a slow synthesize call delays the next).
    struct Played {
        var flings: Int
        var asked: Int
        var seconds: Double
        var lateMax: Double
        var summary: String { String(format: "played=%d/%d seconds=%.1f lateMax=%.2f", flings, asked, seconds, lateMax) }
    }

    /// Plays `bursts` in the list's `frame` (screen points), each fling its own record at its time
    /// (one record of many paths played its first path alone); nil when this XCTest has no
    /// synthesized event records.
    static func play(_ bursts: [Burst], in frame: CGRect) -> Played? {
        guard let recordClass = NSClassFromString("XCSynthesizedEventRecord"),
              let pathClass = NSClassFromString("XCPointerEventPath") else { return nil }
        let add = NSSelectorFromString("addPointerEventPath:")
        let move = NSSelectorFromString("moveToPoint:atOffset:")
        let lift = NSSelectorFromString("liftUpAtOffset:")
        let synthesize = NSSelectorFromString("synthesizeWithError:")
        guard let addIMP = class_getMethodImplementation(recordClass, add),
              let moveIMP = class_getMethodImplementation(pathClass, move),
              let liftIMP = class_getMethodImplementation(pathClass, lift),
              let synthesizeIMP = class_getMethodImplementation(recordClass, synthesize) else { return nil }
        typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
        typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
        typealias Synthesize = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> ObjCBool
        let x = frame.midX
        let stroke: CGFloat = 220
        let started = Date()
        var played = Played(flings: 0, asked: bursts.reduce(0) { $0 + $1.speeds.count }, seconds: 0, lateMax: 0)
        var at = 0.3
        for burst in bursts {
            for (index, speed) in burst.speeds.enumerated() {
                defer { at += index == burst.speeds.count - 1 ? burst.pause : burst.every }
                let wait = at - Date().timeIntervalSince(started)
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                played.lateMax = max(played.lateMax, -wait)
                let startY = frame.minY + frame.height * (burst.deeper ? 0.72 : 0.30)
                let endY = startY + (burst.deeper ? -stroke : stroke)
                let duration = Double(stroke) / speed
                guard let record = make(recordClass, "initWithName:interfaceOrientation:", { imp, object, selector in
                          typealias Init = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject?
                          return unsafeBitCast(imp, to: Init.self)(object, selector, "aziz-pace" as NSString, 1)
                      }),
                      let path = make(pathClass, "initForTouchAtPoint:offset:", { imp, object, selector in
                          typealias Init = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject?
                          return unsafeBitCast(imp, to: Init.self)(object, selector, CGPoint(x: x, y: startY), 0)
                      }) else { return nil }
                let steps = max(4, Int((duration * 120).rounded(.up)))
                for step in 1...steps {
                    let t = Double(step) / Double(steps)
                    unsafeBitCast(moveIMP, to: Move.self)(path, move, CGPoint(x: x, y: startY + (endY - startY) * t), duration * t)
                }
                unsafeBitCast(liftIMP, to: Lift.self)(path, lift, duration)
                unsafeBitCast(addIMP, to: Add.self)(record, add, path)
                if unsafeBitCast(synthesizeIMP, to: Synthesize.self)(record, synthesize, nil).boolValue { played.flings += 1 }
            }
        }
        played.seconds = Date().timeIntervalSince(started)
        return played
    }

    /// `[[cls alloc] <initializer>...]` through the runtime (the classes are XCTest's own, not in
    /// its public headers).
    private static func make(_ cls: AnyClass, _ initializer: String,
                             _ call: (IMP, AnyObject, Selector) -> AnyObject?) -> AnyObject? {
        let alloc = NSSelectorFromString("alloc")
        let initSelector = NSSelectorFromString(initializer)
        guard let method = class_getClassMethod(cls, alloc), let initIMP = class_getMethodImplementation(cls, initSelector),
              class_respondsToSelector(cls, initSelector) else { return nil }
        typealias Alloc = @convention(c) (AnyClass, Selector) -> AnyObject?
        guard let object = unsafeBitCast(method_getImplementation(method), to: Alloc.self)(cls, alloc) else { return nil }
        return call(initIMP, object, initSelector)
    }
}
