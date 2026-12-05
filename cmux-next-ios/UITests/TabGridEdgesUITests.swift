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
        guard let pick = midScreenCard(app, screen: screen) else { return XCTFail("a card mid-screen\n\(app.debugDescription)") }
        let label = pick.label
        let title = String(label.dropLast(", tab".count))
        tap(app, pick.frame)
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
        // The active card's close button is its own ("Close <title>"), at the card's top-trailing corner.
        let close = app.buttons["Close \(title)"].firstMatch
        let top = close.exists ? close.frame.minY : -1
        let card = visibleCards(app, screen: screen).first { abs($0.minY - top) < 1 }
        print("CMUX_GRID_EDGES reveal \(label) top=\(top) card=\(String(describing: card)) restingTop=\(restingTop) topRow=\(topRow) bar=\(bar)")
        XCTAssertTrue(close.exists, "\(title)'s card is on the grid after the jump\n\(app.debugDescription)")
        XCTAssertEqual(top, restingTop, accuracy: 4, "\(title) sits where the first row rests (top \(top), first row \(restingTop))")
        XCTAssertLessThanOrEqual(card?.maxY ?? .infinity, bar + 1, "\(title) ends above the bottom bar (\(String(describing: card)), bar starts \(bar))")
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
            guard let pick = midScreenCard(app, screen: screen) else {
                return XCTFail("a card mid-screen, round \(round)\n\(app.debugDescription)")
            }
            tap(app, pick.frame)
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

    /// The grid's buttons from one snapshot of the tree: a 173-tab grid answers one query per
    /// element read (`allElementsBoundByIndex`, then `frame`) slowly enough that a run nears its
    /// slot's lease; one snapshot reads them all at once.
    @MainActor
    private func gridButtons(_ app: XCUIApplication) -> [(label: String, identifier: String, frame: CGRect)] {
        guard let root = try? app.snapshot() else { return [] }
        var out: [(label: String, identifier: String, frame: CGRect)] = []
        var stack: [any XCUIElementSnapshot] = [root]
        while let node = stack.popLast() {
            if node.elementType == .button { out.append((node.label, node.identifier, node.frame)) }
            stack.append(contentsOf: node.children)
        }
        return out
    }

    /// The grid's cards on screen. A card's own element is framed loosely (its content is laid out at
    /// the page's size and scaled), so each card is read from its close button: 30 pt square at the
    /// card's top-trailing corner, its top the card's top. A card with its title row is one row pitch
    /// less the 16 pt row gap tall, the pitch read from the close buttons' rows.
    @MainActor
    private func visibleCards(_ app: XCUIApplication, screen: CGRect) -> [CGRect] {
        cards(gridButtons(app), screen: screen).map(\.frame)
    }

    /// Each card on screen with its title ("<title>, tab"): the card button whose centre is the card's.
    private func cards(_ buttons: [(label: String, identifier: String, frame: CGRect)], screen: CGRect) -> [(label: String, frame: CGRect)] {
        let closes = buttons.filter { ($0.identifier == "xmark" || $0.label.hasPrefix("Close ")) && $0.frame.width > 10 && $0.frame.width < 60 }
            .map(\.frame)
        let tops = Array(Set(closes.map { ($0.minY * 2).rounded() / 2 })).sorted()
        let pitch = zip(tops, tops.dropFirst()).map { $1 - $0 }.filter { $0 > 100 }.min() ?? 288
        let width = ((screen.width - 48) / 2).rounded(.down)
        let labelled = buttons.filter { $0.label.hasSuffix(", tab") }
        var seen = Set<String>()
        return closes.compactMap { c -> (label: String, frame: CGRect)? in
            let key = "\(Int(c.maxX.rounded())):\(Int(c.minY.rounded()))"
            guard seen.insert(key).inserted else { return nil }
            let card = CGRect(x: c.maxX - width, y: c.minY, width: width, height: pitch - 16)
            let label = labelled.first { abs($0.frame.midX - card.midX) < 2 && $0.frame.contains(c) }?.label ?? ""
            return (label, card)
        }
        .filter { $0.frame.maxY > 0 && $0.frame.minY < screen.height }
    }

    /// A card whose middle is near the screen's.
    @MainActor
    private func midScreenCard(_ app: XCUIApplication, screen: CGRect) -> (label: String, frame: CGRect)? {
        cards(gridButtons(app), screen: screen)
            .filter { !$0.label.isEmpty && $0.frame.minY > screen.height * 0.2 && $0.frame.maxY < screen.height * 0.85 }
            .min { abs($0.frame.midY - screen.height / 2) < abs($1.frame.midY - screen.height / 2) }
    }

    @MainActor
    private func tap(_ app: XCUIApplication, _ frame: CGRect) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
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
