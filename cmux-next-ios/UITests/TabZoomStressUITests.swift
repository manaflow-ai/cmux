import XCTest

/// The Safari-layout tab transitions under stress: the zoom between a page and the tab grid, and
/// the grid's own transitions, measured by the app (`CMUX_TABS_FRAME_LOG=1`, CmuxTabsKit
/// `TabZoomDriver`, `GridReflowLog`) for every transition of the bench, both card shapes and both
/// fixtures. Aziz, 2026-12-20: "Perfect the safari layout tab transitions in workspaces under
/// stress, must build a stressful benchmark and goal is to have 0 lost frames, no hitches, super
/// clean animations."
///
/// Fixtures:
/// - S (stress): `ws-strip` with 150 tabs, terminals, agent chats and web pages in turn; the open
///   terminals print a row every 120 ms, 12 chats run streaming turns back to back, and a busy Mac
///   (`LiveFloodRig`, 44 working agents whose titles change 3 times a second, a report every tick,
///   a notification every half second) keeps the app's lists changing. 12 more workspaces of 30
///   tabs each are never opened before T8.
/// - M (easy): `ws-strip` with 6 idle tabs, and 12 more workspaces of 6.
///
/// Transitions (the acceptance's names), each at least 10 times per shape and fixture:
/// T1 Tabs (page -> grid), T2 Done (grid -> page), T3 card tap (a terminal, a chat, a web page, and
/// on S a card deep in the scrolled grid), T4 pinch from the page released toward the grid and
/// back to the page, T5 reversal (Tabs then Done mid-flight, Done then Tabs) and a card tapped while the
/// grid still arrives, T6 close (✕ and swipe), T7 New Terminal from the grid's (+), T8 the first
/// grid of a workspace not shown yet this launch.
///
/// Every touch that starts a measured transition is synthesized (`AzizFlings.Kit`) and played at
/// its own time: XCUITest's taps wait for the app to idle first, which a busy app never does, and
/// a reversal or a tap during the grid's arrival must land at a set time. The test waits on the
/// app's log file, not on the app's accessibility tree, between them.
///
/// The app logs one row per transition; the test prints one `TABZOOM_BENCH` JSON line per
/// repetition and a `TABZOOM_BENCH_SUMMARY` table, and fails when a repetition misses a frame
/// (bar 1: an interval over 1.5 display frames from the first moving frame to the settle) or
/// starts late (bar 2: input to first moving frame over 34 ms for T1, T2, T4, T5, over 67 ms for
/// T3, T6, T7, T8). The whole matrix, on a fleet simulator:
///
///     cmux-next-ios/scripts/tab-zoom-stress.sh [--ref SHA]
final class TabZoomStressUITests: XCTestCase {
    enum Fixture: String {
        case stress = "S", easy = "M"
    }

    @MainActor func testStressSafari() { bench(.stress, shape: "safari", appearance: "light") }
    @MainActor func testStressViewport() { bench(.stress, shape: "viewport", appearance: "dark") }
    @MainActor func testEasySafari() { bench(.easy, shape: "safari", appearance: "dark") }
    @MainActor func testEasyViewport() { bench(.easy, shape: "viewport", appearance: "light") }

    static let reps = 10
    static let coldWorkspaces = 12

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: - The run

    private var app: XCUIApplication!
    private var screen = CGRect.zero
    private var fixture = Fixture.easy
    private var shape = ""
    private var lines: [String] = []
    private var results: [Result] = []
    private var consumed = 0
    private var tabsPoint = CGPoint.zero
    private var donePoint = CGPoint.zero
    private var plusPoint = CGPoint.zero
    /// Where the last transition left the screen: `page` or `overview` (from its log row).
    private var state = "page"

    struct Result {
        var transition: String
        var variant: String
        var missed: Int
        var startMs: Double
        var limitMs: Double
        var over8: Int
        var longTurns: Int
        var maxFPS: Int
        var ok: Bool { missed == 0 && startMs <= limitMs }
    }

    @MainActor
    private func bench(_ fixture: Fixture, shape: String, appearance: String) {
        self.fixture = fixture
        self.shape = shape
        launch(appearance: appearance)
        defer {
            report()
            app.terminate()
        }
        guard openStrip() else { return }
        calibrate()

        // T1 and T2: Tabs, then Done, from the first terminal's page.
        for rep in 0..<Self.reps {
            measure("T1", "tabs", rep, toOverview: true) { tap(tabsPoint) }
            measure("T2", "done", rep, toOverview: false) { tap(donePoint) }
        }
        // T4: a pinch in on the page, let go toward the grid (then Done back), and a small one let
        // go back to the page.
        for rep in 0..<Self.reps {
            measure("T4", "pinch-to-grid", rep, toOverview: true) { pinch(from: 300, to: 90, seconds: 0.22, hold: 0) }
            measure("T2", "done-after-pinch", rep, toOverview: false) { tap(donePoint) }
            measure("T4", "pinch-back", rep, toOverview: false, phase: "page") { pinch(from: 300, to: 250, seconds: 0.3, hold: 0.25) }
        }
        // T5: Tabs, then Done 120 ms later (the zoom turns back to the page); and Done, then Tabs
        // 120 ms later (back to the grid).
        for rep in 0..<Self.reps {
            measure("T5", "reverse-to-page", rep, toOverview: true, phase: "page", reversal: true) {
                taps([(tabsPoint, 0), (donePoint, 0.12)])
            }
        }
        for rep in 0..<Self.reps {
            measure("T5", "reverse-to-grid", rep, toOverview: false, phase: "overview", reversal: true) {
                taps([(donePoint, 0), (tabsPoint, 0.12)])
            }
        }
        // T5: Tabs, then a card tapped while the grid still arrives (0.18 s in): it opens when the
        // page is on its card. Back and forth between the first two cards.
        let pair = neighbourCards()
        for rep in 0..<Self.reps {
            let target = rep % 2 == 0 ? pair.1 : pair.0
            settle(to: "page")
            let rows = measureRows("T5", "card-while-arriving", rep, count: 2) { taps([(tabsPoint, 0), (target, 0.18)]) }
            if let open = rows.first(where: { ($0["toOverview"] as? Bool) == false }) { record("T5", "card-while-arriving", rep, open) }
        }
        // Back on the first terminal (the pair's left card), whichever page the last rep left.
        if Self.reps % 2 == 1 {
            measure("T1", "tabs", Self.reps, toOverview: true) { tap(tabsPoint) }
            measure("T3", "back", 0, toOverview: false) { tap(pair.0) }
        }
        // T3: a card of each kind, and (S) one deep in the scrolled grid.
        var kinds = ["Terminal", "Chat", "Web"]
        if fixture == .stress { kinds.append("deep") }
        for kind in kinds {
            for rep in 0..<Self.reps {
                measure("T1", "tabs-before-card", rep, toOverview: true) { tap(tabsPoint) }
                if kind == "deep" { scrollGrid(flings: 6 + rep % 4) }
                guard let card = pickCard(kind == "deep" ? nil : kind, avoid: nil) else {
                    XCTFail("T3 \(kind) rep \(rep): no card on screen")
                    measure("T2", "done", rep, toOverview: false) { tap(donePoint) }
                    continue
                }
                measure("T3", kind.lowercased(), rep, toOverview: false) { tap(card.point) }
            }
        }
        // T7: New Terminal from the grid's (+), then Tabs back to the grid.
        measure("T1", "tabs-before-new", 0, toOverview: true) { tap(tabsPoint) }
        for rep in 0..<Self.reps {
            tap(plusPoint)
            let item = app.buttons.matching(NSPredicate(format: "label == 'New Terminal'")).firstMatch
            guard item.waitForExistence(timeout: 8) else {
                XCTFail("T7 rep \(rep): the (+) menu's New Terminal\n\(app.debugDescription)")
                break
            }
            let frame = item.frame
            measure("T7", "new-terminal", rep, toOverview: false) { tap(CGPoint(x: frame.midX, y: frame.midY)) }
            measure("T1", "tabs-after-new", rep, toOverview: true) { tap(tabsPoint) }
        }
        // T6: ✕ and a swipe on cards other than the open one.
        let closes = fixture == .stress ? Self.reps : 6
        for rep in 0..<closes {
            guard let card = pickCard(nil, avoid: "Terminal 1", requireClose: true), let close = card.close else {
                XCTFail("T6 rep \(rep): a card with its ✕")
                break
            }
            measure("T6", "x", rep, toOverview: true, phase: "grid") { tap(close) }
        }
        for rep in 0..<closes {
            guard let card = pickCard(nil, avoid: "Terminal 1") else {
                XCTFail("T6 swipe rep \(rep): a card")
                break
            }
            measure("T6", "swipe", rep, toOverview: true, phase: "grid") { swipeLeft(card.point) }
        }
        measure("T2", "done", Self.reps, toOverview: false) { tap(donePoint) }
        // T8: each time a workspace never shown this launch, its first grid.
        for rep in 0..<Self.reps {
            guard openWorkspace("ws-cold-\(rep)") else {
                XCTFail("T8 rep \(rep): ws-cold-\(rep)")
                break
            }
            measure("T8", "cold-grid", rep, toOverview: true) { tap(tabsPoint) }
            let back = app.buttons["Workspaces"].firstMatch
            if back.waitForExistence(timeout: 5) { back.tap() }
        }
    }

    // MARK: - Launch and calibration

    @MainActor
    private func launch(appearance: String) {
        if let old = TabZoomFrameTimeUITests.logFile() { try? FileManager.default.removeItem(at: old) }
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        var env = [
            "CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_TABS_FRAME_LOG": "1",
            "CMUX_MOBILE_MOCK_STRIP": "1", "CMUX_MOBILE_MOCK_STRIP_MIX": "1",
            "CMUX_MOBILE_MOCK_COLD": "\(Self.coldWorkspaces)",
        ]
        switch fixture {
        case .stress:
            env["CMUX_MOBILE_MOCK_STRIP_TABS"] = "150"
            env["CMUX_MOBILE_MOCK_COLD_TABS"] = "30"
            env["CMUX_MOBILE_TABS_STRESS_STREAM"] = "120"
            env["CMUX_MOBILE_TABS_STRESS_FLOOD"] = "44"
            env["CMUX_MOBILE_TABS_STRESS_CHATS"] = "12"
            env["CMUX_MOBILE_LIST_STREAM"] = "1"
        case .easy:
            env["CMUX_MOBILE_MOCK_STRIP_TABS"] = "6"
            env["CMUX_MOBILE_MOCK_COLD_TABS"] = "6"
        }
        for (k, v) in env { app.launchEnvironment[k] = v }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance, "-devswitch.tabs.cardShape", shape]
        app.launch()
        app.passFirstRunSetup()
        self.app = app
        screen = app.windows.firstMatch.frame
        let config = "{\"fixture\":\"\(fixture.rawValue)\",\"shape\":\"\(shape)\",\"appearance\":\"\(appearance)\",\"env\":\(json(env))}"
        print("TABZOOM_BENCH_CONFIG \(config)")
        lines.append("TABZOOM_BENCH_CONFIG \(config)")
    }

    /// Opens `ws-strip` on its first tab (Terminal 1).
    @MainActor
    private func openStrip() -> Bool {
        guard openWorkspace("ws-strip") else {
            XCTFail("ws-strip\n\(app.debugDescription)")
            return false
        }
        // The page's first seconds (its terminal attaching, the chats starting) are not measured.
        pause(3)
        return true
    }

    /// Opens a workspace from the Workspaces list and waits for its page's Tabs button.
    @MainActor
    private func openWorkspace(_ id: String) -> Bool {
        let row = app.buttons["workspace.row.\(id)"].firstMatch
        let list = app.collectionViews["workspaces.list"].firstMatch
        var tries = 0
        while !(row.exists && row.isHittable), tries < 12 {
            if !row.exists, list.exists { list.swipeUp(velocity: .slow) } else { pause(0.5) }
            tries += 1
        }
        guard row.exists else { return false }
        row.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        guard tabs.waitForExistence(timeout: 20) else { return false }
        let f = tabs.frame
        tabsPoint = CGPoint(x: f.midX, y: f.midY)
        state = "page"
        pause(1.0)
        return true
    }

    /// Where Done and (+) are: the grid opened once (not measured) and read.
    @MainActor
    private func calibrate() {
        tap(tabsPoint)
        _ = waitRows(1, timeout: 8)
        let buttons = gridButtons()
        if let done = buttons.filter({ $0.identifier == "tabs.overview.done" }).map(\.frame).min(by: { $0.width < $1.width }) {
            donePoint = CGPoint(x: done.maxX - min(done.width, done.height) / 2, y: done.midY)
        }
        if let plus = buttons.filter({ $0.identifier == "tabs.overview.new" }).map(\.frame).min(by: { $0.width < $1.width }) {
            plusPoint = CGPoint(x: plus.minX + min(plus.width, plus.height) / 2, y: plus.midY)
        }
        print("TABZOOM_BENCH_POINTS tabs=\(tabsPoint) done=\(donePoint) plus=\(plusPoint) screen=\(screen)")
        XCTAssertNotEqual(donePoint, .zero, "the grid's Done\n\(app.debugDescription)")
        tap(donePoint)
        _ = waitRows(1, timeout: 8)
        pause(0.8)
        consumed = rows().count
    }

    // MARK: - Measuring

    /// Runs `action` (a synthesized touch), waits for the transition's log row and records it.
    @MainActor
    private func measure(_ t: String, _ variant: String, _ rep: Int, toOverview: Bool, phase: String? = nil, reversal: Bool = false,
                         _ action: () -> Void) {
        // Each transition starts where it should: a grid transition (a close) or a zoom to the
        // page from the grid, any other from a page. A repetition that ended elsewhere is put back
        // first, unmeasured.
        let from = (phase == "grid" || !toOverview) && variant != "pinch-back" ? "overview" : "page"
        settle(to: from)
        let got = measureRows(t, variant, rep, count: 1, action)
        guard let row = got.last else {
            XCTFail("\(t) \(variant) rep \(rep): no log row")
            return
        }
        let ended = row["endPhase"] as? String ?? ""
        let expected = phase ?? (toOverview ? "overview" : "page")
        if ended != expected {
            XCTFail("\(t) \(variant) rep \(rep): ended on \(ended), expected \(expected)")
        }
        if reversal, (row["retargets"] as? Int ?? 0) == 0 {
            XCTFail("\(t) \(variant) rep \(rep): the second tap did not turn the zoom")
        }
        record(t, variant, rep, row, reversal: reversal)
    }

    /// Back to `want` (`page` or `overview`) with Done or Tabs when the last transition ended elsewhere.
    @MainActor
    private func settle(to want: String) {
        guard state != want else { return }
        consumed = rows().count
        tap(want == "page" ? donePoint : tabsPoint)
        _ = waitRows(1, timeout: 8)
        pause(0.5)
        print("TABZOOM_BENCH_RESET to=\(want) now=\(state)")
    }

    @MainActor
    private func measureRows(_ t: String, _ variant: String, _ rep: Int, count: Int, _ action: () -> Void) -> [[String: Any]] {
        consumed = rows().count
        action()
        let got = waitRows(count, timeout: 10)
        // The page or grid at rest before the next input (its title and close buttons arrive).
        pause(0.45)
        return got
    }

    @MainActor
    private func record(_ t: String, _ variant: String, _ rep: Int, _ row: [String: Any], reversal: Bool = false) {
        let missed = row["missed"] as? Int ?? -1
        let start = reversal ? (row["retargetMs"] as? Double ?? -1) : (row["inputMs"] as? Double ?? -1)
        let limit = ["T1", "T2", "T4", "T5"].contains(t) ? 34.0 : 67.0
        let result = Result(transition: t, variant: variant, missed: missed, startMs: start, limitMs: limit,
                            over8: row["motionOver8ms"] as? Int ?? 0, longTurns: row["longTurns"] as? Int ?? 0,
                            maxFPS: row["maxFPS"] as? Int ?? 0)
        results.append(result)
        var out = row
        out["fixture"] = fixture.rawValue
        out["shape"] = shape
        out["t"] = t
        out["variant"] = variant
        out["rep"] = rep
        out["benchStartMs"] = start
        out["limitMs"] = limit
        out["pass"] = result.ok
        let line = "TABZOOM_BENCH \(json(out))"
        print(line)
        lines.append(line)
    }

    /// The app's log rows so far.
    private func rows() -> [[String: Any]] {
        guard let file = TabZoomFrameTimeUITests.logFile(), let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    /// Waits for `count` rows after `consumed` (polling the log file, never the app).
    private func waitRows(_ count: Int, timeout: TimeInterval) -> [[String: Any]] {
        let deadline = Date().addingTimeInterval(timeout)
        var all = rows()
        while all.count < consumed + count, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.03)
            all = rows()
        }
        let new = Array(all.dropFirst(consumed))
        consumed = all.count
        if let phase = new.last?["endPhase"] as? String {
            if phase == "page" { state = "page" } else if phase == "overview" || phase == "grid" { state = "overview" }
        }
        return new
    }

    @MainActor
    private func report() {
        var table = ["TABZOOM_BENCH_SUMMARY fixture=\(fixture.rawValue) shape=\(shape)",
                     "| T | variant | reps | missed (reps with any) | start worst ms | limit ms | over 8.3 ms | long turns | max fps | pass |",
                     "|---|---|---|---|---|---|---|---|---|---|"]
        var keys: [String] = []
        for r in results where !keys.contains("\(r.transition) \(r.variant)") { keys.append("\(r.transition) \(r.variant)") }
        for key in keys {
            let group = results.filter { "\($0.transition) \($0.variant)" == key }
            let parts = key.split(separator: " ")
            let missed = group.map(\.missed).reduce(0, +)
            let worst = group.map(\.startMs).max() ?? 0
            table.append("| \(parts[0]) | \(parts[1]) | \(group.count) | \(missed) (\(group.filter { $0.missed > 0 }.count)) | "
                         + String(format: "%.1f", worst) + " | \(Int(group[0].limitMs)) | \(group.map(\.over8).reduce(0, +)) | "
                         + "\(group.map(\.longTurns).reduce(0, +)) | \(group.map(\.maxFPS).max() ?? 0) | \(group.allSatisfy(\.ok) ? "yes" : "NO") |")
        }
        let failing = results.filter { !$0.ok }
        table.append("TABZOOM_BENCH_RESULT fixture=\(fixture.rawValue) shape=\(shape) reps=\(results.count) failing=\(failing.count) "
                     + "bar1_missed=\(results.filter { $0.missed != 0 }.count) bar2_late=\(results.filter { $0.startMs > $0.limitMs }.count)")
        let text = table.joined(separator: "\n")
        print(text)
        let attachment = XCTAttachment(string: (lines + [text]).joined(separator: "\n"))
        attachment.name = "tabzoom-bench-\(fixture.rawValue)-\(shape)"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let file = TabZoomFrameTimeUITests.logFile(), let raw = try? String(contentsOf: file, encoding: .utf8) {
            let rawRows = XCTAttachment(string: raw)
            rawRows.name = "tabs-zoom-frames-\(fixture.rawValue)-\(shape).jsonl"
            rawRows.lifetime = .keepAlways
            add(rawRows)
        }
        XCTAssertGreaterThanOrEqual(results.count, Self.reps * 8, "the matrix ran (\(results.count) repetitions)")
        for r in failing {
            XCTFail(String(format: "%@ %@: %d missed frames, start %.1f ms (limit %.0f)", r.transition, r.variant, r.missed, r.startMs, r.limitMs))
        }
    }

    // MARK: - The grid's cards

    struct Card {
        var label: String
        var point: CGPoint
        var close: CGPoint?
    }

    /// The grid's buttons from one snapshot of the tree.
    @MainActor
    private func gridButtons() -> [(label: String, identifier: String, frame: CGRect)] {
        guard let root = try? app.snapshot() else { return [] }
        var out: [(label: String, identifier: String, frame: CGRect)] = []
        var stack: [any XCUIElementSnapshot] = [root]
        while let node = stack.popLast() {
            if node.elementType == .button { out.append((node.label, node.identifier, node.frame)) }
            stack.append(contentsOf: node.children)
        }
        return out
    }

    /// The cards on screen, each placed from its ✕ (the card's own element is framed loosely).
    @MainActor
    private func cards() -> [Card] {
        let buttons = gridButtons()
        let width = ((screen.width - 48) / 2).rounded(.down)
        let closes = buttons.filter { $0.label.hasPrefix("Close ") && $0.frame.width > 10 && $0.frame.width < 60 }
        return closes.compactMap { c -> Card? in
            let title = String(c.label.dropFirst("Close ".count))
            let card = CGRect(x: c.frame.maxX - width, y: c.frame.minY, width: width, height: width * 1.2)
            let point = CGPoint(x: card.midX, y: card.minY + card.height * 0.45)
            guard point.y > screen.height * 0.16, point.y < screen.height * 0.84 else { return nil }
            return Card(label: title, point: point, close: CGPoint(x: c.frame.midX, y: c.frame.midY))
        }
    }

    /// A card on screen whose title starts with `prefix` (any when nil), not titled `avoid`.
    @MainActor
    private func pickCard(_ prefix: String?, avoid: String?, requireClose: Bool = false) -> Card? {
        let all = cards().filter { card in
            (prefix.map { card.label.hasPrefix($0) } ?? true) && card.label != avoid && (!requireClose || card.close != nil)
        }
        return all.min { abs($0.point.y - screen.height * 0.45) < abs($1.point.y - screen.height * 0.45) }
    }

    /// The first two cards of the grid's first row (Terminal 1 and Chat 2), read on the grid.
    @MainActor
    private func neighbourCards() -> (CGPoint, CGPoint) {
        tap(tabsPoint)
        _ = waitRows(1, timeout: 8)
        pause(0.6)
        let all = cards()
        let a = all.first { $0.label == "Terminal 1" }?.point ?? CGPoint(x: screen.width * 0.27, y: screen.height * 0.3)
        let b = all.first { $0.label == "Chat 2" }?.point ?? CGPoint(x: screen.width * 0.73, y: a.y)
        print("TABZOOM_BENCH_PAIR terminal1=\(a) chat2=\(b)")
        tap(donePoint)
        _ = waitRows(1, timeout: 8)
        pause(0.6)
        consumed = rows().count
        return (a, b)
    }

    // MARK: - Synthesized touches

    @MainActor
    private func tap(_ point: CGPoint) { taps([(point, 0)]) }

    /// Taps at their own times (seconds after the first), in one record: no idle wait between.
    @MainActor
    private func taps(_ list: [(CGPoint, Double)]) {
        guard let kit = AzizFlings.Kit(), let record = kit.record() else {
            for (point, _) in list { app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap() }
            return
        }
        for (point, at) in list {
            guard let path = kit.path(at: point, offset: AzizFlings.lead + at) else { continue }
            kit.lift(path, at: AzizFlings.lead + at + 0.05)
            kit.add(path, to: record)
        }
        _ = kit.synthesize(record)
    }

    /// Two fingers 45° apart closing from `from` to `to` points apart over `seconds`, held still
    /// `hold` seconds, then lifted.
    @MainActor
    private func pinch(from: CGFloat, to: CGFloat, seconds: Double, hold: Double) {
        guard let kit = AzizFlings.Kit(), let record = kit.record() else { return }
        let center = CGPoint(x: screen.midX, y: screen.midY)
        for sign in [-1.0, 1.0] {
            func at(_ d: CGFloat) -> CGPoint { CGPoint(x: center.x + sign * d / 2 * 0.7071, y: center.y + sign * d / 2 * 0.7071) }
            guard let path = kit.path(at: at(from), offset: AzizFlings.lead) else { return }
            let steps = 24
            for step in 1...steps {
                let f = CGFloat(step) / CGFloat(steps)
                kit.move(path, to: at(from + (to - from) * f), at: AzizFlings.lead + seconds * Double(f))
            }
            kit.lift(path, at: AzizFlings.lead + seconds + hold)
            kit.add(path, to: record)
        }
        _ = kit.synthesize(record)
    }

    /// A left fling on a card (swipe to close).
    @MainActor
    private func swipeLeft(_ point: CGPoint) {
        guard let kit = AzizFlings.Kit(), let record = kit.record(), let path = kit.path(at: point, offset: AzizFlings.lead) else { return }
        let steps = 12
        for step in 1...steps {
            let f = CGFloat(step) / CGFloat(steps)
            kit.move(path, to: CGPoint(x: point.x - 240 * f, y: point.y), at: AzizFlings.lead + 0.12 * Double(f))
        }
        kit.lift(path, at: AzizFlings.lead + 0.12)
        kit.add(path, to: record)
        _ = kit.synthesize(record)
    }

    /// Flings the grid up (deeper) `flings` times and lets it rest.
    @MainActor
    private func scrollGrid(flings: Int) {
        let frame = CGRect(x: 0, y: screen.height * 0.2, width: screen.width, height: screen.height * 0.6)
        let burst = AzizFlings.Burst(deeper: true, every: 0.3, speeds: Array(repeating: 2400, count: flings), pause: 0.2)
        _ = AzizFlings.play([burst], in: frame, strategy: .eachFling)
        pause(1.5)
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
