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
    @MainActor func testBenchAziz() {
        bench("aziz", agents: 40, rows: 545, titleHz: 2, addSeconds: 1, closeSeconds: 3, moveSeconds: 4, burst: 0)
    }
    @MainActor func testBenchWorst() {
        bench("worst", agents: 500, rows: 10_000, titleHz: 3, addSeconds: 0.5, closeSeconds: 1, moveSeconds: 1, burst: 300)
    }
    /// The same with live structure on (rows slide to their new places under a moving list), as
    /// his phone runs it.
    @MainActor func testBenchAzizLive() {
        bench("aziz-live", agents: 40, rows: 545, titleHz: 2, addSeconds: 1, closeSeconds: 3, moveSeconds: 4, burst: 0, live: true)
    }
    @MainActor func testBenchWorstLive() {
        bench("worst-live", agents: 500, rows: 10_000, titleHz: 3, addSeconds: 0.5, closeSeconds: 1, moveSeconds: 1, burst: 300, live: true)
    }

    enum Speed: String {
        case slow, medium, fast
    }

    /// The watch's counts: frames measured, frames the reader moved in, the largest move, and frames
    /// in which the rows above the reader changed.
    struct Reading {
        var samples = 0, dragged = 0, shifted = 0, above = 0
        var maxShift: Double = 0
        let raw: String

        /// A count of the frame pace (`flings`, `liftMax`, ...), 0 when absent.
        func value(_ key: String) -> Double {
            for part in raw.split(separator: " ") where part.hasPrefix(key + "=") {
                return Double(part.dropFirst(key.count + 1)) ?? 0
            }
            return 0
        }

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
    private func launch(agents: Int = 8, rows: Int = 120, titleHz: Int = 3, addSeconds: Double = 1, closeSeconds: Double = 0,
                        moveSeconds: Double = 0, burst: Int = 0, live: Bool = false) -> (XCUIApplication, XCUIElement, XCUIElement) {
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
        if closeSeconds > 0 { app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_CLOSE_SECONDS"] = "\(closeSeconds)" }
        if moveSeconds > 0 { app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_MOVE_SECONDS"] = "\(moveSeconds)" }
        if burst > 0 { app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_BURST"] = "\(burst)" }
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

    /// Aziz's flings (`AzizFlings.session`, twice) over a busy Mac, then a resting finger and rest:
    /// the driver for the recording and the app's own counts, nothing asserted. The watch is read only
    /// between phases (each read is an accessibility query on the app's main thread).
    @MainActor
    private func azizPace(live: Bool) {
        let (app, list, watch) = launch(agents: 40, rows: 545, titleHz: 2, addSeconds: 1, live: live)
        defer { app.terminate() }
        let name = "WSSTRESS-aziz-pace" + (live ? "-live" : "")
        Thread.sleep(forTimeInterval: 3)
        let frame = list.frame
        // The first way of sending touches whose burst the list sees as three flings that move it.
        var strategy: AzizFlings.Strategy?
        var tried: [String] = []
        for candidate in [AzizFlings.Strategy.manyPaths, .eachFling, .onePath] {
            let before = read(watch)
            let trial = AzizFlings.play([AzizFlings.calibration], in: frame, strategy: candidate)
            Thread.sleep(forTimeInterval: 1.5)
            let after = read(watch)
            let flings = after.value("flings") - before.value("flings")
            let lift = after.value("liftMax")
            tried.append("\(candidate.rawValue):flings\(Int(flings)),liftMax\(Int(lift)),movingS\(after.value("movingS"))")
            if trial != nil, flings >= 3, lift > max(800, before.value("liftMax")) {
                strategy = candidate
                break
            }
        }
        let before = read(watch)
        let driven = AzizFlings.play(AzizFlings.session + AzizFlings.session, in: frame, strategy: strategy ?? .eachFling)
        // The last fling's coast.
        Thread.sleep(forTimeInterval: 2)
        if driven == nil {
            // No synthesized touches on this Xcode: XCUITest's swipes, at its own pace.
            for _ in 0..<6 { list.swipeUp(velocity: .fast) }
            for _ in 0..<3 { list.swipeDown(velocity: .fast) }
        }
        let moving = read(watch)
        edgeShot(app, "\(name)-after-flings")
        let hold = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        hold.press(forDuration: 0.05, thenDragTo: hold.withOffset(CGVector(dx: 0, dy: -24)), withVelocity: .slow,
                   thenHoldForDuration: 4)
        let held = read(watch)
        Thread.sleep(forTimeInterval: 8)
        let reading = read(watch)
        edgeShot(app, "\(name)-rested")
        let listCounts = (list.value as? String) ?? ""
        let line = "{\"case\":\"aziz-pace\",\"live\":\(live),\"driver\":\"\(driven?.summary ?? "swipes")\",\"calibration\":\"\(tried.joined(separator: " "))\","
            + "\"samples\":\(reading.samples),\"dragged\":\(reading.dragged),\"shifted\":\(reading.shifted),\"maxShift\":\(reading.maxShift),"
            + "\"above\":\(reading.above),\"before\":\"\(before.raw)\",\"afterFlings\":\"\(moving.raw)\",\"afterHold\":\"\(held.raw)\","
            + "\"raw\":\"\(reading.raw)\",\"list\":\"\(listCounts)\"}"
        edgeNote(line, name)
        print("WORKSPACES \(name) \(line)")
    }

    /// The stress bench's loads (Settings > Developer > Performance: "Aziz's Mac" and "Worst case")
    /// under his flings, far enough that the list's pages turn over both ways: 30 flings down the
    /// list, 24 back up, his recorded session, then down again and a tap on the status bar. The
    /// Mac adds, closes and moves workspaces throughout, as the bench does.
    ///
    /// The list shows a window of pages of 100 workspaces. A page that comes or goes is off screen,
    /// so the rows on screen must stay where they are (`pageShifts=0`), a change of pages must
    /// never leave the list showing other rows (`pageLost=0`), and the tap on the status bar must
    /// scroll to the top, not cut to it (`topAnimated`). His recordings of 2026-12-04 showed the
    /// list a page off for the rest of a coast, pushed to its last rows, and a cut to the top.
    @MainActor
    private func bench(_ load: String, agents: Int, rows: Int, titleHz: Int, addSeconds: Double, closeSeconds: Double,
                       moveSeconds: Double, burst: Int, live: Bool = false) {
        let (app, list, watch) = launch(agents: agents, rows: rows, titleHz: titleHz, addSeconds: addSeconds,
                                        closeSeconds: closeSeconds, moveSeconds: moveSeconds, burst: burst, live: live)
        defer { app.terminate() }
        let name = "WSBENCH-\(load)"
        Thread.sleep(forTimeInterval: 4)
        let frame = list.frame
        var strategy: AzizFlings.Strategy?
        for candidate in [AzizFlings.Strategy.manyPaths, .eachFling, .onePath] {
            let before = read(watch)
            let trial = AzizFlings.play([AzizFlings.calibration], in: frame, strategy: candidate)
            Thread.sleep(forTimeInterval: 1.5)
            let after = read(watch)
            if trial != nil, after.value("flings") - before.value("flings") >= 3, after.value("liftMax") > max(800, before.value("liftMax")) {
                strategy = candidate
                break
            }
        }
        func counts() -> String { (list.value as? String) ?? "" }
        func count(_ key: String) -> Int {
            for part in counts().split(separator: " ") where part.hasPrefix(key + "=") { return Int(part.dropFirst(key.count + 1)) ?? 0 }
            return 0
        }
        let fast = [3000.0, 3600, 4200, 4800, 4800, 4800]
        let down = AzizFlings.Burst(deeper: true, every: 0.3, speeds: fast, pause: 0.8)
        let up = AzizFlings.Burst(deeper: false, every: 0.3, speeds: fast, pause: 0.8)
        var phases: [String] = []
        func phase(_ what: String, _ bursts: [AzizFlings.Burst]) {
            let played = AzizFlings.play(bursts, in: frame, strategy: strategy ?? .eachFling)
            if played == nil {
                for burst in bursts { for _ in burst.speeds { if burst.deeper { list.swipeUp(velocity: .fast) } else { list.swipeDown(velocity: .fast) } } }
            }
            // The last fling's coast, and the list at rest after it.
            Thread.sleep(forTimeInterval: 2.5)
            let reading = read(watch)
            phases.append("\(what):shifted\(reading.shifted),max\(reading.maxShift),\(counts().replacingOccurrences(of: " ", with: ","))")
            edgeShot(app, "\(name)-\(what)")
        }
        phase("down", Array(repeating: down, count: 5))
        // Slowly back up across the starts of the pages just passed: where his recording of
        // 2026-12-04 went blank and came to rest at the list's last rows.
        let crawl = AzizFlings.Burst(deeper: false, every: 0.45, speeds: [500, 700, 900, 700, 500, 900], pause: 0.6)
        phase("crawl-up", Array(repeating: crawl, count: 6))
        phase("up", Array(repeating: up, count: 4))
        phase("session", AzizFlings.session)
        phase("down-again", Array(repeating: down, count: 3))
        // A tap on the status bar, pages below the list's top.
        let jumpsBefore = count("topJumps")
        let bar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
        if bar.waitForExistence(timeout: 2) { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.02)).tap() }
        Thread.sleep(forTimeInterval: 0.15)
        edgeShot(app, "\(name)-top-on-the-way")
        Thread.sleep(forTimeInterval: 2)
        edgeShot(app, "\(name)-top")
        let reading = read(watch)
        let listCounts = counts()
        let jumps = count("topJumps") - jumpsBefore
        let line = "{\"case\":\"bench-\(load)\",\"samples\":\(reading.samples),\"shifted\":\(reading.shifted),\"maxShift\":\(reading.maxShift),"
            + "\"pages\":\(count("pages")),\"pageShifts\":\(count("pageShifts")),\"pageShiftMax\":\(count("pageShiftMax")),"
            + "\"pageLost\":\(count("pageLost")),\"topJumps\":\(jumps),\"topAnimated\":\(count("topAnimated")),"
            + "\"pageAsks\":\(count("pageAsks")),\"pageRecovers\":\(count("pageRecovers")),\"pageWalls\":\(count("pageWalls")),"
            + "\"phases\":\"\(phases.joined(separator: " "))\",\"raw\":\"\(reading.raw)\",\"list\":\"\(listCounts)\"}"
        edgeNote(line, name)
        print("WORKSPACES \(name) \(line)")
        XCTAssertEqual(app.state, .runningForeground, "\(name): the app stopped")
        XCTAssertGreaterThan(count("pages"), 4, "\(name): the flings did not turn the list's pages over (\(listCounts))")
        XCTAssertEqual(count("pageLost"), 0, "\(name): a change of pages left the list showing other rows (\(listCounts))")
        XCTAssertEqual(count("pageShifts"), 0,
                       "\(name): a change of pages moved the rows on screen, up to \(count("pageShiftMax")) pt (\(listCounts))")
        XCTAssertEqual(count("pageRecovers"), 0, "\(name): the list was found past its last row with none on screen (\(listCounts))")
        XCTAssertGreaterThan(jumps, 0, "\(name): the tap on the status bar did not bring the first page back (\(listCounts))")
        XCTAssertEqual(count("topAnimated"), count("topJumps"), "\(name): a tap on the status bar cut to the top (\(listCounts))")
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

    /// Deep in the list under 500 busy agents: the Chief tab and back, then a workspace opened and back, a new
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
        let chief = app.tabBars.buttons["Chief"]
        XCTAssertTrue(chief.waitForExistence(timeout: 5), "\(name): no Chief tab\n\(app.debugDescription)")
        chief.tap()
        // Away for two arrivals and more.
        Thread.sleep(forTimeInterval: 7)
        app.tabBars.buttons["Workspaces"].tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5), "\(name): the list did not come back")
        _ = rest(watch, frames: 30, changes: 0, timeout: 10)
        edgeShot(app, "\(name)-back-from-chief")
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
    /// One burst to find how touches reach the list (`WorkspacesStressUITests.azizPace`).
    static let calibration = Burst(deeper: true, every: 0.3, speeds: [2400, 3000, 3600], pause: 0.5)

    static let session: [Burst] = [
        Burst(deeper: true, every: 0.33, speeds: [2100, 2600, 3200], pause: 1.0),
        Burst(deeper: true, every: 0.30, speeds: [1800, 2400, 3000, 3600, 4200, 4800], pause: 0.7),
        Burst(deeper: false, every: 0.30, speeds: [2100, 3000, 3600, 4200], pause: 2.2),
        Burst(deeper: false, every: 0.29, speeds: [2400, 3600, 4000], pause: 1.2),
        Burst(deeper: true, every: 0.32, speeds: [2100, 2700, 3300, 3900, 4500], pause: 0.9),
        Burst(deeper: false, every: 0.30, speeds: [2400, 3300, 4200], pause: 1.5),
    ]

    /// How the touches go to XCTest: one record per burst with one touch path that lands and lifts
    /// again for each fling (`onePath`), one record per burst with a path per fling (`manyPaths`),
    /// or one record per fling (`eachFling`: each waits for the one before, so bursts run slower).
    /// Every record starts its first touch `lead` seconds in: a touch due as the record starts came
    /// all at once (the 2026-12-05 run: 48 pans began, none moved the list).
    enum Strategy: String, CaseIterable {
        case onePath, manyPaths, eachFling
    }

    static let lead = 0.25

    /// What `play` did: the flings it played of those asked, its length, and how late the latest
    /// burst began against its time (a slow synthesize call delays the next).
    struct Played {
        var strategy: Strategy
        var flings: Int
        var asked: Int
        var seconds: Double
        var lateMax: Double
        var summary: String {
            String(format: "strategy=%@ played=%d/%d seconds=%.1f lateMax=%.2f", strategy.rawValue, flings, asked, seconds, lateMax)
        }
    }

    /// Plays `bursts` in the list's `frame` (screen points) with `strategy`, each burst at its
    /// time; nil when this XCTest has no synthesized event records.
    static func play(_ bursts: [Burst], in frame: CGRect, strategy: Strategy) -> Played? {
        guard let kit = Kit() else { return nil }
        let started = Date()
        var played = Played(strategy: strategy, flings: 0, asked: bursts.reduce(0) { $0 + $1.speeds.count }, seconds: 0, lateMax: 0)
        var at = 0.3
        for burst in bursts {
            let flings = burst.speeds.map { speed in Fling(burst: burst, speed: speed, frame: frame) }
            let wait = at - lead - Date().timeIntervalSince(started)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            played.lateMax = max(played.lateMax, -wait)
            switch strategy {
            case .onePath:
                guard let record = kit.record(), let path = kit.path(at: flings[0].start, offset: lead) else { return nil }
                for (index, fling) in flings.enumerated() {
                    let begins = lead + Double(index) * burst.every
                    if index > 0 {
                        kit.move(path, to: fling.start, at: begins - 0.02)
                        kit.press(path, at: begins)
                    }
                    kit.stroke(path, fling, from: begins)
                }
                kit.add(path, to: record)
                if kit.synthesize(record) { played.flings += flings.count }
            case .manyPaths:
                guard let record = kit.record() else { return nil }
                for (index, fling) in flings.enumerated() {
                    let begins = lead + Double(index) * burst.every
                    guard let path = kit.path(at: fling.start, offset: begins) else { return nil }
                    kit.stroke(path, fling, from: begins)
                    kit.add(path, to: record)
                }
                if kit.synthesize(record) { played.flings += flings.count }
            case .eachFling:
                for fling in flings {
                    guard let record = kit.record(), let path = kit.path(at: fling.start, offset: lead) else { return nil }
                    kit.stroke(path, fling, from: lead)
                    kit.add(path, to: record)
                    if kit.synthesize(record) { played.flings += 1 }
                }
            }
            at += Double(flings.count - 1) * burst.every + burst.pause
        }
        played.seconds = Date().timeIntervalSince(started)
        return played
    }

    /// One fling's line: from `start`, 220 pt up (deeper into the list) or down, at `speed`.
    struct Fling {
        var start: CGPoint
        var end: CGPoint
        var duration: Double

        init(burst: Burst, speed: Double, frame: CGRect) {
            let stroke: CGFloat = 220
            start = CGPoint(x: frame.midX, y: frame.minY + frame.height * (burst.deeper ? 0.72 : 0.30))
            end = CGPoint(x: start.x, y: start.y + (burst.deeper ? -stroke : stroke))
            duration = Double(stroke) / speed
        }
    }

    /// XCTest's event record and touch path classes, through the runtime (not in its public headers).
    @MainActor
    struct Kit {
        let recordClass: AnyClass
        let pathClass: AnyClass
        typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        typealias Offset = @convention(c) (AnyObject, Selector, Double) -> Void
        typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
        typealias Synthesize = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> ObjCBool
        let addIMP: IMP, moveIMP: IMP, liftIMP: IMP, pressIMP: IMP, synthesizeIMP: IMP

        init?() {
            guard let recordClass = NSClassFromString("XCSynthesizedEventRecord"),
                  let pathClass = NSClassFromString("XCPointerEventPath"),
                  let addIMP = class_getMethodImplementation(recordClass, NSSelectorFromString("addPointerEventPath:")),
                  let moveIMP = class_getMethodImplementation(pathClass, NSSelectorFromString("moveToPoint:atOffset:")),
                  let liftIMP = class_getMethodImplementation(pathClass, NSSelectorFromString("liftUpAtOffset:")),
                  let pressIMP = class_getMethodImplementation(pathClass, NSSelectorFromString("pressDownAtOffset:")),
                  let synthesizeIMP = class_getMethodImplementation(recordClass, NSSelectorFromString("synthesizeWithError:"))
            else { return nil }
            self.recordClass = recordClass
            self.pathClass = pathClass
            self.addIMP = addIMP
            self.moveIMP = moveIMP
            self.liftIMP = liftIMP
            self.pressIMP = pressIMP
            self.synthesizeIMP = synthesizeIMP
        }

        func record() -> AnyObject? {
            AzizFlings.make(recordClass, "initWithName:interfaceOrientation:") { imp, object, selector in
                typealias Init = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject?
                return unsafeBitCast(imp, to: Init.self)(object, selector, "aziz-pace" as NSString, 1)
            }
        }

        func path(at point: CGPoint, offset: Double) -> AnyObject? {
            AzizFlings.make(pathClass, "initForTouchAtPoint:offset:") { imp, object, selector in
                typealias Init = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject?
                return unsafeBitCast(imp, to: Init.self)(object, selector, point, offset)
            }
        }

        func move(_ path: AnyObject, to point: CGPoint, at offset: Double) {
            unsafeBitCast(moveIMP, to: Move.self)(path, NSSelectorFromString("moveToPoint:atOffset:"), point, offset)
        }

        func press(_ path: AnyObject, at offset: Double) {
            unsafeBitCast(pressIMP, to: Offset.self)(path, NSSelectorFromString("pressDownAtOffset:"), offset)
        }

        /// The fling's moves, a point every 1/120 s from `begins`, and the lift at its end.
        func stroke(_ path: AnyObject, _ fling: Fling, from begins: Double) {
            let steps = max(4, Int((fling.duration * 120).rounded(.up)))
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                let point = CGPoint(x: fling.start.x, y: fling.start.y + (fling.end.y - fling.start.y) * t)
                move(path, to: point, at: begins + fling.duration * t)
            }
            unsafeBitCast(liftIMP, to: Offset.self)(path, NSSelectorFromString("liftUpAtOffset:"), begins + fling.duration)
        }

        func lift(_ path: AnyObject, at offset: Double) {
            unsafeBitCast(liftIMP, to: Offset.self)(path, NSSelectorFromString("liftUpAtOffset:"), offset)
        }

        func add(_ path: AnyObject, to record: AnyObject) {
            unsafeBitCast(addIMP, to: Add.self)(record, NSSelectorFromString("addPointerEventPath:"), path)
        }

        func synthesize(_ record: AnyObject) -> Bool {
            unsafeBitCast(synthesizeIMP, to: Synthesize.self)(record, NSSelectorFromString("synthesizeWithError:"), nil).boolValue
        }
    }

    /// `[[cls alloc] <initializer>...]` through the runtime (the classes are XCTest's own, not in
    /// its public headers).
    fileprivate static func make(_ cls: AnyClass, _ initializer: String,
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
