import XCTest

/// The tab grid against the screen's bars, and the zoom from a card into its tab (T29).
///
/// Aziz, 2026-12-05, on a 173-tab grid: "The safari grid (pane grid?) is affected by top and bottom
/// boundaries", and "There's a slight hitch in pane grid when zooming in; I think safari defines a
/// closer-cropped preview state centered so that zooming in becomes one motion."
///
/// - Edges: Safari's tab overview scrolls its cards under the status bar and the bottom bar (the
///   system's scroll edge softens them); no card stops short of, or is cut at, a bar. Scrolled to
///   the top, the first row starts below the top row (Back, title, More); scrolled to the end, the
///   last row ends above the bottom bar ((+), "N Tabs", Done); mid-scroll, cards are drawn under
///   both bars (a card's frame reaches into the bar's band).
/// - Zoom: a card opens with one continuous motion: once it moves, no frame of the zoom comes late
///   (the app's own frame clock, `CMUX_TABS_FRAME_LOG`; the recording moved a step, then held a
///   frame, for its first eight frames).
///
///     scripts/ci/ios-sim-run --via slot --ref SHA --arg test --arg ui=TabGridEdgesUITests --arg video
final class TabGridEdgesUITests: XCTestCase {
    static let tabs = 173

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testEdgesLight() { edges(appearance: "light") }
    @MainActor func testEdgesDark() { edges(appearance: "dark") }

    @MainActor
    private func edges(appearance: String) {
        let app = openGrid(appearance: appearance)
        let screen = app.windows.firstMatch.frame
        let (topRow, bar) = bands(app, screen: screen)
        print("CMUX_GRID_EDGES \(appearance) screen=\(screen) topRow=\(topRow) bar=\(bar)")
        shot(app, "edges-top-\(appearance)")

        // Scrolled to the top: the first row of cards starts below the top row.
        let first = visibleCards(app, screen: screen).min { $0.minY < $1.minY }
        print("CMUX_GRID_EDGES \(appearance) top first=\(String(describing: first))")
        if let first {
            XCTAssertGreaterThanOrEqual(first.minY, topRow - 1, "\(appearance): the first row starts below the top row (\(first), row ends \(topRow))")
        } else {
            XCTFail("\(appearance): no card on screen\n\(app.debugDescription)")
        }

        // Mid-scroll: cards are drawn under both bars, as Safari's overview, not stopped at them.
        app.swipeUp(velocity: .slow)
        pause(1.2)
        shot(app, "edges-mid-\(appearance)")
        let mid = visibleCards(app, screen: screen)
        let underTop = mid.contains { $0.minY < topRow - 8 }
        let underBar = mid.contains { $0.maxY > bar + 8 }
        print("CMUX_GRID_EDGES \(appearance) mid cards=\(mid.count) underTop=\(underTop) underBar=\(underBar) top=\(mid.map(\.minY).min() ?? -1) bottom=\(mid.map(\.maxY).max() ?? -1)")
        XCTAssertTrue(underTop, "\(appearance): mid-scroll, cards scroll under the top row (min y \(mid.map(\.minY).min() ?? -1), row ends \(topRow))")
        XCTAssertTrue(underBar, "\(appearance): mid-scroll, cards scroll under the bottom bar (max y \(mid.map(\.maxY).max() ?? -1), bar starts \(bar))")

        // Scrolled to the end: the last row ends above the bottom bar.
        for _ in 0 ..< 40 { app.swipeUp(velocity: .fast) }
        pause(1.5)
        shot(app, "edges-end-\(appearance)")
        let last = visibleCards(app, screen: screen).max { $0.maxY < $1.maxY }
        print("CMUX_GRID_EDGES \(appearance) end last=\(String(describing: last))")
        if let last {
            XCTAssertLessThanOrEqual(last.maxY, bar + 1, "\(appearance): the last row ends above the bottom bar (\(last), bar starts \(bar))")
        } else {
            XCTFail("\(appearance): no card at the end\n\(app.debugDescription)")
        }
        app.terminate()
    }

    /// The grid jumps to the active card before the page shrinks into it (Safari): a card not
    /// fully on screen is scrolled to where the first row rests. With the bars' bands as the
    /// scroll view's insets the jump must still land it there, not a band's height off: a
    /// mid-grid card opened, the grid scrolled back to the top, Done, then Tabs.
    @MainActor
    func testRevealsTheActiveCardWhereTheFirstRowRests() {
        let app = openGrid(appearance: "dark")
        let screen = app.windows.firstMatch.frame
        let (topRow, bar) = bands(app, screen: screen)
        let restingTop = visibleCards(app, screen: screen).map(\.minY).min() ?? -1
        for _ in 0 ..< 6 { app.swipeUp(velocity: .fast) }
        pause(1.5)
        let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
        guard let pick = cards.allElementsBoundByIndex.first(where: {
            $0.exists && $0.frame.minY > screen.height * 0.3 && $0.frame.maxY < screen.height * 0.75
        }) else { return XCTFail("a card mid-screen\n\(app.debugDescription)") }
        let label = pick.label
        pick.tap()
        pause(1.6)
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "Tabs on \(label)'s page")
        tabs.tap()
        pause(1.6)
        for _ in 0 ..< 12 { app.swipeDown(velocity: .fast) }
        pause(1.5)
        app.buttons["tabs.overview.done"].firstMatch.tap()
        pause(1.6)
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "Tabs on \(label)'s page, again")
        tabs.tap()
        pause(1.6)
        shot(app, "reveal")
        let card = app.buttons[label].firstMatch
        let frame = card.exists ? card.frame : .zero
        print("CMUX_GRID_EDGES reveal \(label) frame=\(frame) restingTop=\(restingTop) topRow=\(topRow) bar=\(bar)")
        XCTAssertTrue(card.exists && frame.height > 0, "\(label) is on the grid after the jump\n\(app.debugDescription)")
        XCTAssertEqual(frame.minY, restingTop, accuracy: 4, "\(label) sits where the first row rests (\(frame), first row \(restingTop))")
        XCTAssertLessThanOrEqual(frame.maxY, bar + 1, "\(label) ends above the bottom bar (\(frame), bar starts \(bar))")
        app.terminate()
    }

    /// The zoom-in from a card: its frame times from the app's own CADisplayLink log
    /// (`CMUX_TABS_FRAME_LOG`, `TabZoomDriver`, one `TABZOOM_FRAMES` summary per settled zoom), three
    /// cards mid-grid. Printed as `TABZOOM_IN` lines for before/after; the video shows the motion.
    @MainActor
    func testZoomInFromCardFrameTimes() throws {
        if let old = TabZoomFrameTimeUITests.logFile() { try? FileManager.default.removeItem(at: old) }
        let app = openGrid(appearance: "dark", frameLog: true)
        let screen = app.windows.firstMatch.frame
        for round in 0 ..< 3 {
            app.swipeUp(velocity: .slow)
            pause(1.2)
            let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
            let pick = cards.allElementsBoundByIndex.first { $0.exists && $0.frame.minY > screen.height * 0.3 && $0.frame.maxY < screen.height * 0.75 }
            guard let pick else { return XCTFail("a card mid-screen, round \(round)\n\(app.debugDescription)") }
            pick.tap()
            pause(1.6)
            shot(app, "zoom-in-\(round)")
            let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
            XCTAssertTrue(tabs.waitForExistence(timeout: 10), "the page's Tabs button, round \(round)")
            tabs.tap()
            pause(1.6)
        }
        app.terminate()
        let text = TabZoomFrameTimeUITests.logFile().flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let rows = text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let ins = rows.filter { ($0["toOverview"] as? Bool) == false }
        for r in rows { print("TABZOOM_IN \(r)") }
        XCTAssertGreaterThanOrEqual(ins.count, 3, "three zoom-ins logged (\(rows.count) zooms)")
        let worst = ins.compactMap { $0["worstMs"] as? Double }.max() ?? 0
        let late = ins.compactMap { $0["over16ms"] as? Int }.reduce(0, +)
        // One motion: once the card moves, every frame comes at the display's rate. The log's
        // `motionOver16ms` counts the late frames after the first moving one; a log without it
        // (an app before it) moved from its second frame, so its later first frames are counted.
        let motionLate = ins.map { row -> Int in
            if let n = row["motionOver16ms"] as? Int { return n }
            let first = (row["firstMs"] as? [Double]) ?? []
            return first.dropFirst(2).filter { $0 > 1000.0 / 60 + 0.5 }.count
        }
        let start = ins.compactMap { $0["startMs"] as? Double }.max() ?? -1
        print("TABZOOM_IN_SUMMARY zooms=\(ins.count) worstMs=\(worst) over16ms=\(late) motionLate=\(motionLate) startMs=\(start) first=\(ins.map { $0["firstMs"] ?? [] })")
        XCTAssertEqual(motionLate.reduce(0, +), 0, "each zoom-in moves at the display's rate once it starts (late moving frames per zoom: \(motionLate))")
        // The tap still answers at once: the zoom moves within a few frames.
        if start >= 0 { XCTAssertLessThan(start, 150, "the zoom moves within 150 ms of the tap (\(start) ms)") }
    }

    // MARK: - Helpers

    @MainActor
    private func openGrid(appearance: String, frameLog: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "\(Self.tabs)"
        if frameLog { app.launchEnvironment["CMUX_TABS_FRAME_LOG"] = "1" }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 20), "Tabs\n\(app.debugDescription)")
        tabs.tap()
        XCTAssertTrue(app.staticTexts["workspace.grid.title"].waitForExistence(timeout: 10), "the grid\n\(app.debugDescription)")
        pause(1.5)
        return app
    }

    /// The top row's bottom (Back, the title, More) and the bottom bar's top ((+), "N Tabs", Done).
    @MainActor
    private func bands(_ app: XCUIApplication, screen: CGRect) -> (CGFloat, CGFloat) {
        let more = app.buttons["tabs.overview.more"].firstMatch
        let new = app.buttons["tabs.overview.new"].firstMatch
        let topRow = more.exists ? more.frame.maxY : screen.height * 0.12
        let bar = new.exists ? new.frame.minY : screen.height * 0.9
        return (topRow, bar)
    }

    /// The grid's cards on screen (their accessibility frames), labelled "<title>, tab".
    @MainActor
    private func visibleCards(_ app: XCUIApplication, screen: CGRect) -> [CGRect] {
        app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'")).allElementsBoundByIndex
            .compactMap { $0.exists ? $0.frame : nil }
            .filter { $0.width > 60 && $0.maxY > 0 && $0.minY < screen.height }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "grid-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
