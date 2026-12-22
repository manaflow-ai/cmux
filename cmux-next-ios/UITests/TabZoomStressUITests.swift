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

    /// The same again, in the same simulator after it: the second launch finds the first one's app data.
    @MainActor func testEasyClosesAgain() { testEasyCloses() }
    @MainActor func testEasyClosesAgain2() { testEasyCloses() }
    @MainActor func testEasyClosesAgain3() { testEasyCloses() }
    /// The closes on a launch that first empties the app's data container (`CMUX_MOBILE_BENCH_WIPE`).
    @MainActor func testEasyClosesWiped() {
        extraEnv["CMUX_MOBILE_BENCH_WIPE"] = "1"
        testEasyCloses()
    }

    /// M's closes alone, for a profile: 20 New Terminals from the grid's (+), then T6's ✕ and swipe,
    /// 5 each (the bench's T6 after its T7).
    @MainActor func testEasyCloses() {
        fixture = .easy
        shape = "safari"
        launch(appearance: "dark")
        addTeardownBlock { @MainActor [weak self] in
            guard let self else { return }
            self.noteIfGone()
            self.report()
            self.app.terminate()
        }
        guard openStrip() else { return }
        calibrate()
        measure("T1", "tabs-before-new", 0, toOverview: true) { tap(tabsPoint) }
        for rep in 0..<(2 * Self.reps) {
            tap(plusPoint)
            let item = app.buttons.matching(NSPredicate(format: "label == 'New Terminal'")).firstMatch
            guard item.waitForExistence(timeout: 8) else {
                undriven("T7", "new-terminal", rep, "the (+) menu's New Terminal\n\(app.debugDescription)")
                continue
            }
            let frame = item.frame
            measure("T7", "new-terminal", rep, toOverview: false) { tap(CGPoint(x: frame.midX, y: frame.midY)) }
            measure("T1", "tabs-after-new", rep, toOverview: true) { tap(tabsPoint) }
        }
        for rep in 0..<5 {
            guard let card = pickCard(nil, avoid: "Terminal 1", requireClose: true, inactive: true), let close = card.close else {
                undriven("T6", "x", rep, "no inactive card with its ✕ on screen")
                continue
            }
            measure("T6", "x", rep, toOverview: true, phase: "grid") { tap(close) }
        }
        for rep in 0..<5 {
            guard let card = pickCard(nil, avoid: "Terminal 1", inactive: true) else {
                undriven("T6", "swipe", rep, "no inactive card on screen")
                continue
            }
            measure("T6", "swipe", rep, toOverview: true, phase: "grid") { swipeLeft(card.point) }
        }
    }

    /// A card tapped while the grid arrives, alone on M: each tap opens its card, and Done brings
    /// the page back after it. The bench's M runs from 434ca472 on lost these taps and then every
    /// Done after them: the screen sat on the grid under a keyboard that covered Done ("reset to
    /// page: still on overview", 2026-12-21).
    @MainActor func testEasyCardWhileArriving() {
        fixture = .easy
        shape = "safari"
        launch(appearance: "dark")
        defer { app.terminate() }
        guard openStrip() else { return }
        calibrate()
        for rep in 0..<4 {
            measure("T1", "tabs", rep, toOverview: true) { tap(tabsPoint) }
            measure("T2", "done", rep, toOverview: false) { tap(donePoint) }
        }
        let pair = neighbourCards()
        var opened = 0, keyboards = 0, stuck = 0
        var notes: [String] = []
        for rep in 0..<Self.reps {
            let target = rep % 2 == 0 ? pair.1 : pair.0
            let at = midFlight(toOverview: true, 0.10)
            let got = measureRows("T5", "card-while-arriving", rep, count: 2) { taps([(tabsPoint, 0), (target, at)]) }
            let opens = got.contains { ($0["toOverview"] as? Bool) == false }
            let keyboard = app.keyboards.firstMatch.exists
            if opens { opened += 1 }
            if keyboard { keyboards += 1 }
            // Back on a page, unmeasured: Done (or nothing, when the card opened).
            var tries = 0
            while state != "page", tries < 3 {
                tries += 1
                consumed = rows().count
                tap(donePoint)
                if waitRows(1, timeout: 8).isEmpty { state = onGrid() ? "overview" : "page" }
                pause(0.5)
            }
            if state != "page" { stuck += 1 }
            let note = "TABZOOM_ARRIVE rep=\(rep) rows=\(got.map { $0["endPhase"] as? String ?? "?" }) opened=\(opens) keyboard=\(keyboard) "
                + "doneTries=\(tries) back=\(state == "page")"
            print(note)
            notes.append(note)
            if keyboard || state != "page" { shot("arrive-\(rep)") }
            if state != "page" { break }
        }
        let result = "TABZOOM_ARRIVE_RESULT reps=\(notes.count) opened=\(opened) keyboard=\(keyboards) stuck=\(stuck)"
        print(result)
        let attachment = XCTAttachment(string: (notes + [result]).joined(separator: "\n"))
        attachment.name = "tabzoom-arrive"
        attachment.lifetime = .keepAlways
        add(attachment)
        attachLogs()
        XCTAssertEqual(stuck, 0, "Done brought the page back after every card tapped while the grid arrived")
        XCTAssertEqual(keyboards, 0, "no keyboard came up over the grid")
        XCTAssertEqual(opened, Self.reps, "every card tapped while the grid arrived opened")
    }

    /// The tabs button, then a tap on the terminal page right behind it (down as the tabs button
    /// lifts, up 50 ms later, as the zoom takes the page): the grid comes with no keyboard over it,
    /// and Done brings the page back. The tap gave the terminal the keyboard over the grid, where
    /// it covered Done for the rest of the run (`TerminalViewController.takesTaps`, 2026-12-21).
    @MainActor func testEasyTapOnPageBehindTabs() {
        fixture = .easy
        shape = "safari"
        launch(appearance: "dark")
        defer { app.terminate() }
        guard openStrip() else { return }
        calibrate()
        let page = CGPoint(x: screen.midX, y: screen.height * 0.4)
        var keyboards = 0, stuck = 0
        for rep in 0..<5 {
            settle(to: "page")
            _ = measureRows("T1", "tabs-then-page-tap", rep, count: 1) { tapsBackToBack([tabsPoint, page]) }
            let keyboard = app.keyboards.firstMatch.exists
            if keyboard { keyboards += 1; shot("page-tap-\(rep)") }
            var tries = 0
            while state != "page", tries < 3 {
                tries += 1
                consumed = rows().count
                tap(donePoint)
                if waitRows(1, timeout: 8).isEmpty { state = onGrid() ? "overview" : "page" }
                pause(0.5)
            }
            if state != "page" { stuck += 1 }
            print("TABZOOM_PAGE_TAP rep=\(rep) keyboard=\(keyboard) back=\(state == "page")")
            if state != "page" { break }
        }
        attachLogs()
        let straddled = pageTapsStraddlingTheZoom(at: page)
        print("TABZOOM_PAGE_TAP straddled=\(straddled)")
        XCTAssertGreaterThan(straddled, 0, "no page tap came down before the zoom and lifted after it began: the test drove nothing")
        XCTAssertEqual(keyboards, 0, "a tap on the page behind the tabs button brought the keyboard up over the grid")
        XCTAssertEqual(stuck, 0, "Done brought the page back")
    }

    /// The reversals alone on M: Tabs then Done mid-flight turns the zoom back to the page, and
    /// Done then Tabs back to the grid (`measure`'s `reversal`: a second tap that did not turn the
    /// zoom is an undriven repetition, which fails).
    @MainActor func testEasyReversals() {
        fixture = .easy
        shape = "safari"
        launch(appearance: "light")
        defer { app.terminate() }
        guard openStrip() else { return }
        calibrate()
        for rep in 0..<4 {
            measure("T1", "tabs", rep, toOverview: true) { tap(tabsPoint) }
            measure("T2", "done", rep, toOverview: false) { tap(donePoint) }
        }
        for rep in 0..<5 {
            let at = midFlight(toOverview: true, 0.08)
            measure("T5", "reverse-to-page", rep, toOverview: true, phase: "page", reversal: true) { taps([(tabsPoint, 0), (donePoint, at)]) }
        }
        for rep in 0..<5 {
            let at = midFlight(toOverview: false, 0.08)
            measure("T5", "reverse-to-grid", rep, toOverview: false, phase: "overview", reversal: true) { taps([(donePoint, 0), (tabsPoint, at)]) }
        }
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.name = "tabzoom-reversals"
        attachment.lifetime = .keepAlways
        add(attachment)
        attachLogs()
    }

    /// S's Tabs and Done from three open tabs in turn (the first terminal, the chat beside it, the
    /// terminal again), 6 each: whether the zoom's cost follows the open tab or the time since
    /// launch. The bench's S runs missed 8-14 frames a zoom from the first terminal's page in its
    /// first minutes and 1-3 from the pages its card taps opened later (2026-12-21).
    @MainActor func testStressOpenTab() { openTabStages() }
    /// The same with S's shells still (no printing).
    @MainActor func testStressOpenTabStillShells() { openTabStages(without: ["CMUX_MOBILE_TABS_STRESS_STREAM"]) }
    /// The same with S's chats still (no turns running).
    @MainActor func testStressOpenTabStillChats() { openTabStages(without: ["CMUX_MOBILE_TABS_STRESS_CHATS", "CMUX_MOBILE_LIST_STREAM"]) }
    /// The same with no busy Mac.
    @MainActor func testStressOpenTabNoFlood() { openTabStages(without: ["CMUX_MOBILE_TABS_STRESS_FLOOD"]) }

    @MainActor private func openTabStages(without: [String] = []) {
        withoutEnv = without
        fixture = .stress
        shape = "safari"
        launch(appearance: "light")
        defer { app.terminate() }
        guard openStrip() else { return }
        calibrate()
        let pair = neighbourCards()
        let names = ["terminal1", "chat2", "terminal1-again", "chat2-again"]
        let opens: [CGPoint?] = [nil, pair.1, pair.0, pair.1]
        for index in 0..<names.count {
            let name = names[index]
            if let card = opens[index] {
                measure("T1", "tabs-to-open-\(name)", index, toOverview: true) { tap(tabsPoint) }
                measure("T3", "open-\(name)", index, toOverview: false) { tap(card) }
            }
            for rep in 0..<6 {
                measure("T1", "tabs-from-\(name)", rep, toOverview: true) { tap(tabsPoint) }
                measure("T2", "done-to-\(name)", rep, toOverview: false) { tap(donePoint) }
            }
        }
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.name = "tabzoom-open-tab"
        attachment.lifetime = .keepAlways
        add(attachment)
        attachLogs()
    }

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
    /// Fixture settings left out of this launch (`testStressOpenTab*`: which load makes S's zoom cost).
    private var withoutEnv: [String] = []
    /// Launch environment a test adds (testEasyClosesWiped).
    private var extraEnv: [String: String] = [:]
    private var results: [Result] = []
    private var consumed = 0
    private var tabsPoint = CGPoint.zero
    private var donePoint = CGPoint.zero
    private var plusPoint = CGPoint.zero
    /// Where the last transition left the screen: `page` or `overview` (from its log row).
    private var state = "page"
    /// Seconds from a tap on Tabs (true) or Done (false) to the zoom's first moving frame, as the
    /// plain T1 and T2 repetitions so far measured them (`midFlight`).
    private var starts: [Bool: [Double]] = [:]
    /// The screenshots attached so far (one per name).
    private var shots: Set<String> = []
    /// The app quit mid-bench (`noteIfGone`).
    private var gone = false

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
        // In a teardown block, not a `defer`: an XCUITest error (a query or a screenshot of an app
        // that crashed) ends the test by an exception that skips a `defer`, and the repetitions
        // measured until then were lost with it (an M run that crashed in its fifth minute left
        // no row at all). XCTest runs teardown blocks however the test ended.
        addTeardownBlock { @MainActor [weak self] in
            guard let self else { return }
            self.noteIfGone()
            self.report()
            self.app.terminate()
        }
        guard openStrip() else { return }
        calibrate()

        // T1 and T2: Tabs, then Done, from the first terminal's page.
        for rep in 0..<Self.reps {
            measure("T1", "tabs", rep, toOverview: true) { tap(tabsPoint) }
            measure("T2", "done", rep, toOverview: false) { tap(donePoint) }
        }
        // T4: a pinch in on the page, let go toward the grid (then Done back), and a small one held
        // still and let go back to the page.
        for rep in 0..<Self.reps {
            measure("T4", "pinch-to-grid", rep, toOverview: true) { pinch(to: 0.35, seconds: 0.45, hold: 0) }
            measure("T2", "done-after-pinch", rep, toOverview: false) { tap(donePoint) }
            measure("T4", "pinch-back", rep, toOverview: false, phase: "page") { pinch(to: 0.85, seconds: 0.45, hold: 0.3) }
        }
        // T5: Tabs, then Done 80 ms into the zoom (it turns back to the page); and Done, then Tabs
        // 80 ms into the zoom (back to the grid). "Into the zoom": after its first moving frame
        // (`midFlight`), not after the first tap: under S the app takes 150-500 ms from a tap to
        // the zoom's first frame.
        for rep in 0..<Self.reps {
            let at = midFlight(toOverview: true, 0.08)
            measure("T5", "reverse-to-page", rep, toOverview: true, phase: "page", reversal: true) {
                taps([(tabsPoint, 0), (donePoint, at)])
            }
        }
        for rep in 0..<Self.reps {
            let at = midFlight(toOverview: false, 0.08)
            measure("T5", "reverse-to-grid", rep, toOverview: false, phase: "overview", reversal: true) {
                taps([(donePoint, 0), (tabsPoint, at)])
            }
        }
        // T5: Tabs, then a card tapped while the grid still arrives (100 ms into the zoom): it
        // opens at once from its card (`TabZoomDriver.openWhileArriving`: the cut-short flight
        // logs a `handoff` row), else once the page is on its card. Back and forth between the
        // first two cards.
        let pair = neighbourCards()
        for rep in 0..<Self.reps {
            let target = rep % 2 == 0 ? pair.1 : pair.0
            settle(to: "page")
            let at = midFlight(toOverview: true, 0.10)
            let rows = measureRows("T5", "card-while-arriving", rep, count: 2) { taps([(tabsPoint, 0), (target, at)]) }
            guard var open = rows.first(where: { ($0["toOverview"] as? Bool) == false }) else {
                undriven("T5", "card-while-arriving", rep, "no row of the card opening (rows: \(rows.map { $0["endPhase"] as? String ?? "?" }))")
                shot("T5-card-while-arriving-no-open")
                continue
            }
            // Whether the tap reached the arriving grid (a handoff) or the settled one.
            let handoff = rows.contains { ($0["endPhase"] as? String) == "handoff" }
            open["handoff"] = handoff
            open["secondTapAt"] = at
            if !handoff { print("TABZOOM_BENCH_NOTE T5 card-while-arriving rep \(rep): the card opened from the settled grid (no handoff)") }
            record("T5", "card-while-arriving", rep, open)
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
                // Another card than the open one; when the open tab's card is the only one of its kind
                // on screen (M shows 4 of its 6 cards), that one (the tap zooms into it all the same).
                let picked = pickCard(kind == "deep" ? nil : kind, avoid: nil, inactive: true)
                    ?? (kind == "deep" ? nil : pickCard(kind, avoid: nil))
                guard let card = picked else {
                    undriven("T3", kind.lowercased(), rep, "no \(kind) card on screen")
                    measure("T2", "done", rep, toOverview: false) { tap(donePoint) }
                    continue
                }
                measure("T3", kind.lowercased(), rep, toOverview: false) { tap(card.point) }
            }
        }
        // T7: New Terminal from the grid's (+), then Tabs back to the grid. M's 6 tabs cannot give
        // T6 its 2 x 10 inactive cards to close: there T7 runs until the grid has them.
        measure("T1", "tabs-before-new", 0, toOverview: true) { tap(tabsPoint) }
        let newTabs = fixture == .easy ? 2 * Self.reps : Self.reps
        for rep in 0..<newTabs {
            tap(plusPoint)
            let item = app.buttons.matching(NSPredicate(format: "label == 'New Terminal'")).firstMatch
            guard item.waitForExistence(timeout: 8) else {
                undriven("T7", "new-terminal", rep, "the (+) menu's New Terminal\n\(app.debugDescription)")
                continue
            }
            let frame = item.frame
            measure("T7", "new-terminal", rep, toOverview: false) { tap(CGPoint(x: frame.midX, y: frame.midY)) }
            measure("T1", "tabs-after-new", rep, toOverview: true) { tap(tabsPoint) }
        }
        // T6: ✕ and a swipe on cards other than the open one.
        let closes = Self.reps
        for rep in 0..<closes {
            guard let card = pickCard(nil, avoid: "Terminal 1", requireClose: true, inactive: true), let close = card.close else {
                undriven("T6", "x", rep, "no inactive card with its ✕ on screen")
                continue
            }
            measure("T6", "x", rep, toOverview: true, phase: "grid") { tap(close) }
        }
        for rep in 0..<closes {
            guard let card = pickCard(nil, avoid: "Terminal 1", inactive: true) else {
                undriven("T6", "swipe", rep, "no inactive card on screen")
                continue
            }
            measure("T6", "swipe", rep, toOverview: true, phase: "grid") { swipeLeft(card.point) }
        }
        measure("T2", "done", Self.reps, toOverview: false) { tap(donePoint) }
        // T8: each time a workspace never shown this launch, its first grid. Opened by its link
        // (`cmux://workspace/ws_N`, `AppStore.mockLinkIDs`: ws-strip is workspace 1, ws-cold-K is
        // K + 2) from the page this leaves: under S the Workspaces list re-sorts 3 times a second
        // under the busy Mac's 44 agents, and the cold rows sat below a dozen swipes of them.
        for rep in 0..<Self.reps {
            guard openWorkspace("ws-cold-\(rep)", link: rep + 2) else {
                undriven("T8", "cold-grid", rep, "ws-cold-\(rep) did not open\n\(app.debugDescription)")
                continue
            }
            measure("T8", "cold-grid", rep, toOverview: true) { tap(tabsPoint) }
            settle(to: "page")
        }
    }

    // MARK: - Launch and calibration

    @MainActor
    private func launch(appearance: String) {
        if let old = TabZoomFrameTimeUITests.logFile() {
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.removeItem(at: Self.touchLog(beside: old))
        }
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
        for (k, v) in extraEnv { env[k] = v }
        for key in withoutEnv { env[key] = nil }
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
        // By its link first (ws-strip is workspace 1, `AppStore.mockLinkIDs`): under S the Workspaces
        // list re-sorts several times a second, and twelve swipes once ended among the flood's rows
        // with ws-strip never on screen. The list is the fallback.
        guard openWorkspace("ws-strip", link: 1) || openWorkspace("ws-strip") else {
            XCTFail("ws-strip\n\(app.debugDescription)")
            return false
        }
        // The page's first seconds (its terminal attaching, the chats starting) are not measured.
        pause(3)
        return true
    }

    /// Opens a workspace, from the Workspaces list or (`link`: its number, `AppStore.mockLinkIDs`)
    /// by its cmux link, and waits for its page's Tabs button.
    @MainActor
    private func openWorkspace(_ id: String, link: Int? = nil) -> Bool {
        if let link {
            app.open(URL(string: "cmux://workspace/ws_" + String(format: "%032x", link))!)
            guard app.descendants(matching: .any)["workspace.\(id)"].firstMatch.waitForExistence(timeout: 20) else { return false }
        } else {
            let row = app.buttons["workspace.row.\(id)"].firstMatch
            let list = app.collectionViews["workspaces.list"].firstMatch
            var tries = 0
            while !(row.exists && row.isHittable), tries < 12 {
                if !row.exists, list.exists { list.swipeUp(velocity: .slow) } else { pause(0.5) }
                tries += 1
            }
            guard row.exists else { return false }
            row.tap()
        }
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
            undriven(t, variant, rep, "no log row")
            shot("\(t)-\(variant)-no-row")
            // No zoom ran (or none settled in time): where the screen is, for the next reset.
            pause(1.0)
            state = onGrid() ? "overview" : "page"
            return
        }
        let ended = row["endPhase"] as? String ?? ""
        let expected = phase ?? (toOverview ? "overview" : "page")
        if ended != expected {
            XCTFail("\(t) \(variant) rep \(rep): ended on \(ended), expected \(expected)")
        }
        if reversal, (row["retargets"] as? Int ?? 0) == 0 {
            // Not a reversal: its start (`retargetMs`) is not measured, so it is not a repetition.
            undriven(t, variant, rep, "the second tap did not turn the zoom (ended on \(ended))")
            return
        }
        record(t, variant, rep, row, reversal: reversal)
    }

    /// Back to `want` (`page` or `overview`) with Done or Tabs when the last transition ended elsewhere.
    /// A reset tap that logs no row ran no zoom: the screen was not where `state` said (a
    /// transition that logged nothing), so it reads where it is from the tree (between measured
    /// windows) and goes again, instead of tapping Done on a page or Tabs on the grid every rep.
    @MainActor
    private func settle(to want: String) {
        var tries = 0
        while state != want, tries < 3 {
            tries += 1
            consumed = rows().count
            tap(want == "page" ? donePoint : tabsPoint)
            if waitRows(1, timeout: 8).isEmpty { state = onGrid() ? "overview" : "page" }
            pause(0.5)
            print("TABZOOM_BENCH_RESET to=\(want) now=\(state) try=\(tries)")
        }
        if state != want { XCTFail("reset to \(want): still on \(state)") }
    }

    /// The settled grid is on screen (its Done is in the tree only there). Never inside a measured window.
    @MainActor
    private func onGrid() -> Bool { app.buttons["tabs.overview.done"].firstMatch.exists }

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
        if !reversal, ["T1", "T2"].contains(t), (row["kind"] as? String) == "tap", let toOverview = row["toOverview"] as? Bool, start > 0 {
            starts[toOverview, default: []].append(start / 1000)
        }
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

    /// A repetition the bench could not drive (no card to tap, a tap that did not reach the zoom):
    /// a `TABZOOM_BENCH_UNDRIVEN` line, which fails the run (`tab_zoom_stress_report.py`), not a skip.
    @MainActor
    private func undriven(_ t: String, _ variant: String, _ rep: Int, _ why: String) {
        let line = "TABZOOM_BENCH_UNDRIVEN " + json(["fixture": fixture.rawValue, "shape": shape, "t": t, "variant": variant, "rep": rep,
                                                     "why": String(why.prefix(300))])
        print(line)
        lines.append(line)
        shot("undriven-\(t)-\(variant)")
        XCTFail("\(t) \(variant) rep \(rep): \(why)")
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
        attachLogs()
        XCTAssertGreaterThanOrEqual(results.count, Self.reps * 8, "the matrix ran (\(results.count) repetitions)")
        for r in failing {
            XCTFail(String(format: "%@ %@: %d missed frames, start %.1f ms (limit %.0f)", r.transition, r.variant, r.missed, r.startMs, r.limitMs))
        }
    }

    /// The app's frame log and its touch log (`TransitionProbe`: each touch's view and the zoom's
    /// phase as it came), attached as they are.
    @MainActor
    private func attachLogs() {
        guard let file = TabZoomFrameTimeUITests.logFile() else { return }
        for (url, name) in [(file, "tabs-zoom-frames"), (Self.touchLog(beside: file), "tabs-touches")] {
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let attachment = XCTAttachment(string: raw)
            attachment.name = "\(name)-\(fixture.rawValue)-\(shape).jsonl"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    static func touchLog(beside frames: URL) -> URL { frames.deletingLastPathComponent().appendingPathComponent("tabs-touches.jsonl") }

    /// How many touches at `point` (the app's touch log, in points) came down while the zoom
    /// rested on the page and lifted after it had begun: the taps that race the zoom's start.
    @MainActor
    private func pageTapsStraddlingTheZoom(at point: CGPoint) -> Int {
        guard let frames = TabZoomFrameTimeUITests.logFile(),
              let raw = try? String(contentsOf: Self.touchLog(beside: frames), encoding: .utf8) else { return 0 }
        var downOnPage = false, count = 0
        for line in raw.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let touch = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let x = touch["x"] as? Double, let y = touch["y"] as? Double,
                  abs(x - Double(point.x)) < 2, abs(y - Double(point.y)) < 2 else { continue }
            let zoom = touch["zoom"] as? String ?? ""
            let resting = zoom.isEmpty || zoom.hasPrefix("page")
            switch touch["touch"] as? String {
            case "down": downOnPage = resting
            case "up": if downOnPage, !resting { count += 1 }; downOnPage = false
            default: break
            }
        }
        return count
    }

    /// When a second touch goes down (seconds after the first went down, `taps`) to land `after`
    /// seconds into a zoom started by a tap (toward the grid, or the page): the first tap lifts
    /// 50 ms in, and its zoom moves first this run's median start after that lift (`starts`: the
    /// app times a tap from its lift).
    private func midFlight(toOverview: Bool, _ after: Double) -> Double {
        let recent = (starts[toOverview] ?? []).suffix(10).sorted()
        let median = recent.isEmpty ? 0.034 : recent[recent.count / 2]
        let at = 0.05 + median + after
        print(String(format: "TABZOOM_BENCH_MIDFLIGHT toOverview=%@ medianStart=%.3f at=%.3f", toOverview ? "true" : "false", median, at))
        return at
    }

    /// The app is gone mid-bench (it crashed): a `TABZOOM_BENCH_CRASHED` line, which fails the run
    /// (`tab_zoom_stress_report.py`), once. True while it runs.
    @MainActor
    @discardableResult
    private func noteIfGone() -> Bool {
        guard !gone else { return false }
        guard app.state == .notRunning else { return true }
        gone = true
        // The app's uncaught exception, if that is how it went (`TransitionProbe`'s handler).
        let reason = TabZoomFrameTimeUITests.logFile()
            .flatMap { try? String(contentsOf: $0.deletingLastPathComponent().appendingPathComponent("tabs-exception.txt"), encoding: .utf8) }
            .map { String($0.prefix { $0 != "\n" }) } ?? ""
        let line = "TABZOOM_BENCH_CRASHED " + json(["fixture": fixture.rawValue, "shape": shape, "afterReps": results.count, "exception": reason])
        print(line)
        lines.append(line)
        XCTFail("the app quit mid-bench after \(results.count) repetitions (a crash: its report is attached)")
        return false
    }

    /// The screen, attached once per `name` (after a measured window, never inside one).
    @MainActor
    private func shot(_ name: String) {
        // A screenshot of an app that is gone is an XCUITest error that ends the test.
        guard noteIfGone() else { return }
        guard !shots.contains(name) else { return }
        shots.insert(name)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "tabzoom-\(fixture.rawValue)-\(shape)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - The grid's cards

    struct Card {
        var label: String
        var point: CGPoint
        var close: CGPoint?
        /// The open tab's card (drawn by its page on the grid).
        var active = false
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
    /// A grid card is a "<title>, tab" element and a ✕ labelled "Close" (its title in the hint,
    /// which a snapshot does not carry): the ✕ takes the title of the card element whose top
    /// trailing corner is nearest its own. The open tab's card is drawn by its page, whose ✕ is
    /// "Close <title>". (Reading only "Close <title>" found the open tab's card alone: no chat or
    /// web card for T3, and T6 swiped the open card, which logs no close.)
    @MainActor
    private func cards() -> [Card] {
        let buttons = gridButtons()
        let width = ((screen.width - 48) / 2).rounded(.down)
        let tabs = buttons.compactMap { b -> (title: String, frame: CGRect)? in
            guard b.label.hasSuffix(", tab"), b.frame.width > 40 else { return nil }
            return (String(b.label.dropLast(", tab".count)), b.frame)
        }
        // A card's ✕ carries its symbol's name as its identifier ("xmark").
        let closes = buttons.filter { ($0.label == "Close" || $0.label.hasPrefix("Close ")) && ($0.identifier.isEmpty || $0.identifier == "xmark")
            && $0.frame.width > 10 && $0.frame.width < 60 }
        var out: [Card] = []
        for c in closes {
            let card = CGRect(x: c.frame.maxX - width, y: c.frame.minY, width: width, height: width * 1.2)
            let point = CGPoint(x: card.midX, y: card.minY + card.height * 0.45)
            guard point.y > screen.height * 0.16, point.y < screen.height * 0.84 else { continue }
            let active = c.label != "Close"
            let title: String
            if active {
                title = String(c.label.dropFirst("Close ".count))
            } else {
                // The card element is framed loosely (wider and taller than the card, from above it):
                // of those holding the ✕, the one whose top trailing corner is nearest it.
                let mid = CGPoint(x: c.frame.midX, y: c.frame.midY)
                func gap(_ f: CGRect) -> CGFloat { abs(f.maxX - c.frame.maxX) + abs(f.minY - c.frame.minY) }
                guard let t = tabs.filter({ $0.frame.contains(mid) }).min(by: { gap($0.frame) < gap($1.frame) }) else { continue }
                title = t.title
            }
            // The open card's ✕ shows twice (its page's "Close <title>" over the grid card's own):
            // one card. Cards are told apart by place, not title: new terminals are all "zsh".
            if let i = out.firstIndex(where: { abs(($0.close?.x ?? -99) - c.frame.midX) < 4 && abs(($0.close?.y ?? -99) - c.frame.midY) < 4 }) {
                if active { out[i].label = title }
                out[i].active = out[i].active || active
                continue
            }
            out.append(Card(label: title, point: point, close: CGPoint(x: c.frame.midX, y: c.frame.midY), active: active))
        }
        let line = "TABZOOM_BENCH_CARDS " + out.map { "\($0.label)\($0.active ? "*" : "")@\(Int($0.point.x)),\(Int($0.point.y))" }.joined(separator: " ")
        print(line)
        lines.append(line)
        if !out.contains(where: { !$0.active }) {
            // What the tree held when no card but the open one was read (the undriven T3 and T6 reps).
            func rect(_ f: CGRect) -> String { "\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))" }
            let raw = "TABZOOM_BENCH_CARDS_RAW buttons=\(buttons.count) tabs=" + tabs.prefix(16).map { "\($0.title)@\(rect($0.frame))" }.joined(separator: "|")
                + " closes=" + buttons.filter { $0.label == "Close" || $0.label.hasPrefix("Close ") }.prefix(16)
                    .map { "\($0.label)#\($0.identifier)@\(rect($0.frame))" }.joined(separator: "|")
            print(raw)
            lines.append(raw)
        }
        return out
    }

    /// A card on screen of `kind` (any when nil), not titled `avoid`, and (`inactive`) not the open tab's.
    @MainActor
    private func pickCard(_ kind: String?, avoid: String?, requireClose: Bool = false, inactive: Bool = false) -> Card? {
        let all = cards().filter { card in
            (kind.map { Self.kind(of: card.label) == $0 } ?? true) && card.label != avoid && (!requireClose || card.close != nil)
                && !(inactive && card.active)
        }
        return all.min { abs($0.point.y - screen.height * 0.45) < abs($1.point.y - screen.height * 0.45) }
    }

    /// A card's kind from its title (`MockData.mockMixedTabs`): "Terminal N" (a new terminal is
    /// "zsh"), a chat by its task ("Fix the flaky test N"; its tab is "Chat N"), and the rest web
    /// pages ("Web N", or the page's title once it loaded: "Example Domain").
    static func kind(of title: String) -> String {
        if title.hasPrefix("Terminal ") || title == "zsh" { return "Terminal" }
        if title.hasPrefix("Fix the flaky test") || title.hasPrefix("Chat ") { return "Chat" }
        return "Web"
    }

    /// The first two cards of the grid's first row (Terminal 1 and Chat 2), read on the grid.
    @MainActor
    private func neighbourCards() -> (CGPoint, CGPoint) {
        tap(tabsPoint)
        _ = waitRows(1, timeout: 8)
        pause(0.6)
        let all = cards()
        let a = all.first { $0.label == "Terminal 1" }?.point ?? CGPoint(x: screen.width * 0.27, y: screen.height * 0.3)
        let b = all.first { Self.kind(of: $0.label) == "Chat" && $0.label.hasSuffix(" 2") }?.point ?? CGPoint(x: screen.width * 0.73, y: a.y)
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

    /// Taps at their own times (seconds after the first touch went down), each held 50 ms, each in
    /// a record of its own, the next sent when its time comes. XCTest plays a record's touches with
    /// no wait where no finger is down: a second path in the first tap's record came down as the
    /// first lifted, whatever its time (the app's touch log, 2026-12-21), so a reversal's Done or
    /// Tabs reached the screen before the zoom it was to turn had begun, and a card tapped "while
    /// the grid arrives" landed on the page still under the finger; and a path that lands again
    /// after it lifted played nothing at all. A record's touch lands about its lead after the
    /// call; the call returns once it has played (about 0.3 s after it started for the first tap,
    /// which is when the earliest second tap can come).
    @MainActor
    private func taps(_ list: [(CGPoint, Double)]) {
        guard let kit = AzizFlings.Kit() else {
            for (point, _) in list { app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap() }
            return
        }
        let started = Date()
        let firstLead = AzizFlings.lead
        for (index, (point, at)) in list.enumerated() {
            // A later tap's record starts with its touch nearly at once: its time is when it is sent.
            let lead = index == 0 ? firstLead : 0.02
            guard let record = kit.record(), let path = kit.path(at: point, offset: lead) else { continue }
            kit.lift(path, at: lead + 0.05)
            kit.add(path, to: record)
            let wait = firstLead + at - lead - Date().timeIntervalSince(started)
            if index > 0, wait > 0 { Thread.sleep(forTimeInterval: wait) }
            _ = kit.synthesize(record)
        }
    }

    /// Taps one right after the other, in one record: XCTest plays each path as the one before it
    /// lifts (each held 50 ms; the idle time between paths is dropped), so the second comes down
    /// while the first tap's action is still on its way to the screen. Paths that share an offset
    /// play together, as fingers down at once (the first version: the "page tap" came down with
    /// the tabs button and lifted before the zoom), and a path whose offset is the one before it's
    /// lift came apart into stray touches (2026-12-21); 100 ms apart they play back to back.
    @MainActor
    private func tapsBackToBack(_ points: [CGPoint]) {
        guard let kit = AzizFlings.Kit(), let record = kit.record() else { return }
        for (index, point) in points.enumerated() {
            let down = AzizFlings.lead + 0.1 * Double(index)
            guard let path = kit.path(at: point, offset: down) else { continue }
            kit.lift(path, at: down + 0.05)
            kit.add(path, to: record)
        }
        _ = kit.synthesize(record)
    }

    /// Two fingers far apart on the page (where `BrowserPinchZoomUITests` puts them) closing to
    /// `scale` of their distance over `seconds`, held still `hold` seconds, then lifted, as
    /// `TwoFingers` sends it: they rest 50 ms before they move, 12 steps. The pinch this replaced
    /// (fingers 300 pt apart, closing in 0.22 s, from a record's 0.25 s lead) never drove the
    /// zoom: no T4 repetition logged a row (2026-12-20).
    @MainActor
    private func pinch(to scale: CGFloat, seconds: Double, hold: Double) {
        let mid = CGPoint(x: screen.midX, y: screen.minY + screen.height * 0.48)
        let sent = TwoFingers.pinch(CGPoint(x: screen.width * 0.16, y: mid.y - 160), CGPoint(x: screen.width * 0.84, y: mid.y + 160),
                                    to: scale, duration: seconds, hold: hold)
        if !sent { print("TABZOOM_BENCH_NOTE the pinch was not sent") }
    }

    /// A left fling on a card (swipe to close): XCTest's own press-and-drag, 260 pt at 1,600 pt/s.
    /// The synthesized path this replaced (its last move and its lift at one time) closed no card
    /// in any repetition ("no log row", 2026-12-21).
    @MainActor
    private func swipeLeft(_ point: CGPoint) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: point.x, dy: point.y))
        let end = origin.withOffset(CGVector(dx: point.x - 260, dy: point.y))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(1600), thenHoldForDuration: 0)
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
