import XCTest

/// Every terminal tab of a workspace shows its key row and composer, whichever way the tab is
/// reached (Aziz, 2026-12-04: "for some reason im unable to see the compsoer bar on oaritcular tabs
/// in ios. a seirous bag. i cant pinpoint it to a reason."). His workspace had several terminal
/// tabs side by side in the strip; the one not attached yet showed its kept frame with no key row
/// and no composer under it, while its neighbours had both.
///
/// Each test is the `ws-terminal-tabs` demo on the strip workspace with its nine tabs in one pane
/// (`CMUX_MOBILE_MOCK_STRIP_PANES=1`): Well-being check, Ho, Greeting Message (agents), zsh, Swift
/// docs (a page), the long-titled terminal, server, tests and git. server (`t-strip-solo`) is not
/// attached (connecting, its kept frame on screen, as the SR tab was) unless a test says otherwise;
/// the other terminals attach (the mock shell). At every stop the dock is checked as
/// TerminalComposerAlwaysUITests checks it: the composer field, the compose key and the Control key
/// are there, inside the window and drawn (their pixels are not the page's flat background), and a
/// touch on the key row and on the composer reaches the page's dock, as the page's own report
/// (`terminal.dock.probe`, kept beside each screen) hit-tests them. XCUITest's own hittable is kept
/// in each stop's facts, not judged: the quick slide's feedback layer is an unlabeled full-screen
/// accessibility node that makes it say no on any page (cmux#74743). The keyboard walk taps the field by its point instead, and requires the field to
/// take the keyboard: a cover over the dock takes that tap.
final class TerminalTabDockUITests: XCTestCase {
    /// The strip's order (one pane).
    static let order = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs",
                        "t-strip-long", "t-strip-solo", "t-strip-tests", "t-strip-git"]
    static let terminals = ["t-strip-zsh", "t-strip-long", "t-strip-solo", "t-strip-tests", "t-strip-git"]
    static let titles = ["t-strip-zsh": "zsh", "t-strip-long": "A very long tab title that never fits in one chip",
                         "t-strip-solo": "server", "t-strip-tests": "tests", "t-strip-git": "git"]
    /// server waits to attach; the rest attach.
    static let serverConnecting = "t-strip-solo=connecting"

    /// Each stop's verdict, attached at the end of the walk as one table (`attachStops`).
    private var stops: [String] = []

    override func setUp() {
        // Every stop is checked and shot even when one fails (the broken build's frames).
        continueAfterFailure = true
    }

    // MARK: Paths

    /// A cold launch straight onto each terminal tab, its neighbours mounting beside it.
    @MainActor func testLaunchOntoEachTabDark() throws { try launchOntoEachTab("dark") }
    @MainActor func testLaunchOntoEachTabLight() throws { try launchOntoEachTab("light") }

    /// Paging through the strip with a drag, one tab at a time, out and back.
    @MainActor func testSwipeAcrossTabsDark() throws { try swipeAcrossTabs("dark") }
    @MainActor func testSwipeAcrossTabsLight() throws { try swipeAcrossTabs("light") }

    /// A tap on a chip, near and far (a tab whose page was never mounted).
    @MainActor func testChipTapDark() throws { try chipTaps("dark") }
    @MainActor func testChipTapLight() throws { try chipTaps("light") }

    /// Zoomed out to the grid and a card picked.
    @MainActor func testGridPickDark() throws { try gridPicks("dark") }
    @MainActor func testGridPickLight() throws { try gridPicks("light") }

    /// The app to the background and back, on the waiting tab and on an attached one.
    @MainActor func testBackgroundForegroundDark() throws { try backgroundForeground("dark") }
    @MainActor func testBackgroundForegroundLight() throws { try backgroundForeground("light") }

    /// The quick slide's dock picks the tab.
    @MainActor func testQuickSlideDockDark() throws { try quickSlideDock("dark") }
    @MainActor func testQuickSlideDockLight() throws { try quickSlideDock("light") }

    /// A new terminal tab from the New Tab menu, then back to the tabs before it.
    @MainActor func testNewTabAndBackDark() throws { try newTabAndBack("dark") }
    @MainActor func testNewTabAndBackLight() throws { try newTabAndBack("light") }

    /// The waiting tab's link goes offline, then attaches; an attached neighbour drops and comes back.
    @MainActor func testReconnectDark() throws { try reconnect("dark") }
    @MainActor func testReconnectLight() throws { try reconnect("light") }

    /// Every terminal waiting (connecting, or no session yet at all), paged through.
    @MainActor func testAllWaitingDark() throws { try allWaiting("dark") }
    @MainActor func testAllWaitingLight() throws { try allWaiting("light") }

    /// A cold launch whose pages come before the Mac's sessions (placeholders), then every tab's
    /// session arrives in place while the active tab and its neighbours are mounted, as on a phone.
    @MainActor func testColdLaunchSessionsArriveDark() throws { try coldLaunchSessionsArrive("dark") }
    @MainActor func testColdLaunchSessionsArriveLight() throws { try coldLaunchSessionsArrive("light") }

    /// The keyboard up on one tab, then a swipe to the next.
    @MainActor func testKeyboardThenSwipeDark() throws { try keyboardThenSwipe("dark") }
    @MainActor func testKeyboardThenSwipeLight() throws { try keyboardThenSwipe("light") }

    // MARK: The browser's key bar (Aziz, 2026-12-04)

    /// "when I'm focused in the browser keyboard with the shortcuts bar up, and switch to terminal
    /// after that, it stays": the page is the Mac's browser streamed (a synthetic Mac), its
    /// keyboard and key bar up, then another tab by each route (a swipe back and forward, a chip
    /// near and two away to the agent chat, a grid pick, a new browser tab, Back to Workspaces).
    /// The key bar and the keyboard go with the browser tab, and the terminal's own composer takes
    /// typing with no key bar of the browser's over it.
    @MainActor func testBrowserKeyBarLeavesWithItsTabDark() throws { try browserKeyBarLeaves("dark") }
    @MainActor func testBrowserKeyBarLeavesWithItsTabLight() throws { try browserKeyBarLeaves("light") }

    /// The same by the quick slide's dock.
    @MainActor func testBrowserKeyBarQuickSlideDark() throws { try browserKeyBarQuickSlide("dark") }
    @MainActor func testBrowserKeyBarQuickSlideLight() throws { try browserKeyBarQuickSlide("light") }

    /// The browser tab beside the terminal on screen (a live page, mounted) whose page focuses a
    /// field by itself: the keyboard and the key bar never rise over the terminal. Then the
    /// terminal's keyboard up and a swipe to the browser: the terminal's keyboard goes, and the
    /// browser's comes on its Keyboard button.
    @MainActor func testBrowserBesideTheTerminalDark() throws { try browserBesideTheTerminal("dark") }
    @MainActor func testBrowserBesideTheTerminalLight() throws { try browserBesideTheTerminal("light") }

    // MARK: Walks

    @MainActor
    private func coldLaunchSessionsArrive(_ look: String) throws {
        defer { attachStops() }
        // On the tab beside server, then on server itself, when the sessions arrive (6 s).
        for start in ["t-strip-long", "t-strip-solo"] {
            let app = launch(look: look, start: start, all: "cold", script: "6:*=live")
            checkDock(app, "\(look)-upgrade-\(short(start))-0-placeholder", tab: start)
            pause(6.0)
            checkDock(app, "\(look)-upgrade-\(short(start))-1-live", tab: start)
            for (n, tab) in ["t-strip-solo", "t-strip-tests", "t-strip-solo", "t-strip-long"].enumerated() {
                let from = activeID(app).flatMap { Self.order.firstIndex(of: $0) } ?? 0
                let to = Self.order.firstIndex(of: tab)!
                if from == to { continue }
                page(app, forward: to > from)
                waitActive(app, tab)
                checkDock(app, "\(look)-upgrade-\(short(start))-\(n + 2)-\(short(tab))", tab: tab)
            }
            app.terminate()
        }
    }

    @MainActor
    private func keyboardThenSwipe(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-long")
        checkDock(app, "\(look)-keyboard-0-long", tab: "t-strip-long")
        pause(2.0)
        for (n, tab) in ["t-strip-solo", "t-strip-tests", "t-strip-solo"].enumerated() {
            let field = app.textViews["terminal.composer.field"]
            if field.waitForExistence(timeout: 5) {
                // By its point, as a finger taps: whatever is drawn over the field takes the tap.
                field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                // This tab's field takes the typing (a keyboard already up from the last tab is not enough).
                let focus = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
                let typing = XCTWaiter().wait(for: [focus], timeout: 5) == .completed && app.keyboards.firstMatch.exists
                shoot(app.screenshot(), "\(look)-keyboard-\(n + 1)-before-swipe")
                XCTAssertTrue(typing, "\(look): a tap on the composer field of \(activeID(app) ?? "-") starts typing there")
                stops.append("\(look)-keyboard-\(n + 1)-before-swipe\t\(typing ? "ok" : "MISSING: the tap on the field did not start typing there")\t-")
            }
            let from = activeID(app).flatMap { Self.order.firstIndex(of: $0) } ?? 0
            page(app, forward: Self.order.firstIndex(of: tab)! > from)
            waitActive(app, tab)
            checkDock(app, "\(look)-keyboard-\(n + 1)-\(short(tab))", tab: tab)
        }
    }

    @MainActor
    private func launchOntoEachTab(_ look: String) throws {
        defer { attachStops() }
        for tab in Self.terminals {
            let app = launch(look: look, start: tab)
            checkDock(app, "\(look)-launch-\(short(tab))-first", tab: tab)
            // The side pages mount once the open settles (`StripNeighbourWake`, 600 ms and 50 ms).
            pause(3.0)
            checkDock(app, "\(look)-launch-\(short(tab))-settled", tab: tab)
            app.terminate()
        }
    }

    @MainActor
    private func swipeAcrossTabs(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-zsh")
        checkDock(app, "\(look)-swipe-0-zsh", tab: "t-strip-zsh")
        pause(2.0)
        // Out to git, past the page, and back to zsh.
        let path = ["t-strip-docs", "t-strip-long", "t-strip-solo", "t-strip-tests", "t-strip-git",
                    "t-strip-tests", "t-strip-solo", "t-strip-long", "t-strip-docs", "t-strip-zsh"]
        var previous = "t-strip-zsh"
        for (n, tab) in path.enumerated() {
            let forward = Self.order.firstIndex(of: tab)! > Self.order.firstIndex(of: previous)!
            page(app, forward: forward)
            waitActive(app, tab)
            previous = tab
            guard Self.terminals.contains(tab) else { continue }
            checkDock(app, "\(look)-swipe-\(n + 1)-\(short(tab))", tab: tab)
        }
    }

    @MainActor
    private func chipTaps(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-zsh")
        checkDock(app, "\(look)-chip-0-zsh", tab: "t-strip-zsh")
        pause(2.0)
        // Near (the next terminal), then far (a page never mounted beside the active one).
        for (n, tab) in ["t-strip-long", "t-strip-solo", "t-strip-git", "t-strip-solo", "t-strip-zsh", "t-strip-solo"].enumerated() {
            tapChip(app, tab)
            waitActive(app, tab)
            checkDock(app, "\(look)-chip-\(n + 1)-\(short(tab))", tab: tab)
        }
    }

    @MainActor
    private func gridPicks(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-zsh")
        checkDock(app, "\(look)-grid-0-zsh", tab: "t-strip-zsh")
        pause(2.0)
        for (n, tab) in ["t-strip-solo", "t-strip-tests", "t-strip-solo", "t-strip-long", "t-strip-solo"].enumerated() {
            let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
            guard tabs.waitForExistence(timeout: 5) else {
                XCTFail("\(look) grid \(tab): no Tabs button")
                continue
            }
            tabs.tap()
            pause(1.2)
            shoot(app.screenshot(), "\(look)-grid-\(n + 1)-\(short(tab))-overview")
            // The grid's card ("server, tab"); a bare title is the strip's chip, hidden under the grid.
            guard let point = gridCard(app, Self.titles[tab]!) else {
                XCTFail("\(look) grid \(tab): no card to pick\n\(app.debugDescription)")
                continue
            }
            shoot(app.screenshot(), "\(look)-grid-\(n + 1)-\(short(tab))-card")
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
            waitActive(app, tab)
            checkDock(app, "\(look)-grid-\(n + 1)-\(short(tab))", tab: tab)
        }
    }

    @MainActor
    private func backgroundForeground(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-solo")
        checkDock(app, "\(look)-bg-0-server", tab: "t-strip-solo")
        pause(2.0)
        roundTrip(app)
        checkDock(app, "\(look)-bg-1-server-foreground", tab: "t-strip-solo")
        page(app, forward: true)
        waitActive(app, "t-strip-tests")
        checkDock(app, "\(look)-bg-2-tests", tab: "t-strip-tests")
        roundTrip(app)
        checkDock(app, "\(look)-bg-3-tests-foreground", tab: "t-strip-tests")
        page(app, forward: false)
        waitActive(app, "t-strip-solo")
        checkDock(app, "\(look)-bg-4-server", tab: "t-strip-solo")
        roundTrip(app)
        checkDock(app, "\(look)-bg-5-server-foreground", tab: "t-strip-solo")
    }

    @MainActor
    private func quickSlideDock(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-zsh", extra: ["-devswitch.tabs.quickSlide", "dock"])
        checkDock(app, "\(look)-dock-0-zsh", tab: "t-strip-zsh")
        pause(2.0)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        for (n, tab) in ["t-strip-solo", "t-strip-git", "t-strip-solo", "t-strip-long"].enumerated() {
            let s = strip.frame
            let origin = app.coordinate(withNormalizedOffset: .zero)
            // Nine tabs and New Tab across the dock.
            let cell = (app.frame.width - 32) / CGFloat(Self.order.count + 1)
            let index = CGFloat(Self.order.firstIndex(of: tab)!)
            origin.withOffset(CGVector(dx: app.frame.midX, dy: s.midY)).press(
                forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: 16 + (index + 0.5) * cell, dy: s.midY)),
                withVelocity: 400, thenHoldForDuration: 0.6)
            pause(1.0)
            waitActive(app, tab)
            checkDock(app, "\(look)-dock-\(n + 1)-\(short(tab))", tab: tab)
        }
    }

    @MainActor
    private func newTabAndBack(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-git")
        checkDock(app, "\(look)-newtab-0-git", tab: "t-strip-git")
        pause(2.0)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        var tries = 0
        while !menu.exists, tries < 4 {
            center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)), withVelocity: 2000, thenHoldForDuration: 0)
            _ = menu.waitForExistence(timeout: 1.5)
            tries += 1
        }
        let row = app.buttons["tabs.newTabMenu.terminal"]
        if menu.exists, row.waitForExistence(timeout: 3) {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: row.frame.midX, dy: row.frame.midY)).tap()
            pause(3.0)
            dismissKeyboard(app)
            checkDock(app, "\(look)-newtab-1-new", tab: nil)
        } else {
            XCTFail("\(look): the New Tab menu did not open\n\(app.debugDescription)")
        }
        for (n, tab) in ["t-strip-git", "t-strip-tests", "t-strip-solo"].enumerated() {
            page(app, forward: false)
            waitActive(app, tab)
            checkDock(app, "\(look)-newtab-\(n + 2)-\(short(tab))", tab: tab)
        }
    }

    @MainActor
    private func reconnect(_ look: String) throws {
        defer { attachStops() }
        // server: connecting, then offline at 8 s, attached at 14 s. tests: attached, dropped at
        // 8 s (reattaching), back at 14 s.
        let app = launch(look: look, start: "t-strip-solo", script: "8:t-strip-solo=offline;8:t-strip-tests=reattaching;14:t-strip-solo=attached;14:t-strip-tests=attached")
        checkDock(app, "\(look)-reconnect-0-server-connecting", tab: "t-strip-solo")
        pause(8.0)
        checkDock(app, "\(look)-reconnect-1-server-offline", tab: "t-strip-solo")
        page(app, forward: true)
        waitActive(app, "t-strip-tests")
        checkDock(app, "\(look)-reconnect-2-tests-reattaching", tab: "t-strip-tests")
        pause(5.0)
        checkDock(app, "\(look)-reconnect-3-tests-attached", tab: "t-strip-tests")
        page(app, forward: false)
        waitActive(app, "t-strip-solo")
        checkDock(app, "\(look)-reconnect-4-server-attached", tab: "t-strip-solo")
    }

    @MainActor
    private func allWaiting(_ look: String) throws {
        defer { attachStops() }
        for state in ["connecting", "cold"] {
            let app = launch(look: look, start: "t-strip-long", states: "", all: state)
            checkDock(app, "\(look)-\(state)-0-long", tab: "t-strip-long")
            pause(2.0)
            for (n, tab) in ["t-strip-solo", "t-strip-tests", "t-strip-git", "t-strip-tests", "t-strip-solo", "t-strip-long"].enumerated() {
                let forward = n < 3
                page(app, forward: forward)
                waitActive(app, tab)
                checkDock(app, "\(look)-\(state)-\(n + 1)-\(short(tab))", tab: tab)
            }
            app.terminate()
        }
    }

    @MainActor
    private func browserKeyBarLeaves(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-docs", browser: "resize")
        XCTAssertTrue(app.descendants(matching: .any)["browser.stream"].firstMatch.waitForExistence(timeout: 30),
                      "\(look): the streamed page\n\(app.debugDescription)")
        pause(2.0)
        // Back to zsh and forward to the long-titled terminal by a swipe; chips to each; a chip
        // two tabs away to the agent chat; a grid pick.
        let routes: [(name: String, tab: String)] = [("swipe-back", "t-strip-zsh"), ("swipe-forward", "t-strip-long"),
                                                     ("chip-near", "t-strip-zsh"), ("chip-next", "t-strip-long"),
                                                     ("chip-chat", "t-strip-greeting"), ("grid", "t-strip-zsh")]
        for (n, route) in routes.enumerated() {
            let label = "\(look)-bar-\(n + 1)-\(route.name)"
            guard raiseBrowserKeyBar(app, label) else { continue }
            switch route.name {
            case "swipe-back": page(app, forward: false)
            case "swipe-forward": page(app, forward: true)
            case "grid":
                let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
                if tabs.waitForExistence(timeout: 5) { tabs.tap() }
                pause(1.2)
                if let point = gridCard(app, Self.titles[route.tab]!) {
                    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
                } else {
                    XCTFail("\(label): no card to pick\n\(app.debugDescription)")
                }
            default: tapChip(app, route.tab)
            }
            waitActive(app, route.tab)
            checkBarGone(app, label, tab: route.tab)
            backToBrowser(app)
        }
        // A new browser tab: its address field takes the keyboard, with no key bar of the page left.
        if raiseBrowserKeyBar(app, "\(look)-bar-7-new-browser-tab") {
            if openNewTabMenu(app, keepingBrowserKeyBar: true) {
                let row = app.buttons["tabs.newTabMenu.browser"]
                if row.waitForExistence(timeout: 3) {
                    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: row.frame.midX, dy: row.frame.midY)).tap()
                } else {
                    XCTFail("\(look): no New Browser Tab row\n\(app.debugDescription)")
                }
                pause(2.0)
                let bar = app.buttons["browser.key.done"].exists
                let typing = app.keyboards.firstMatch.exists
                shoot(app.screenshot(), "\(look)-bar-7-new-browser-tab-1-address")
                stops.append("\(look)-bar-7-new-browser-tab-1-address\t\(bar ? "MISSING: the first page's key bar over the new tab's address field" : "ok")\t-")
                XCTAssertFalse(bar, "\(look): the first page's key bar stayed over the new tab's address field (keyboard \(typing))")
                dismissKeyboard(app)
                for _ in 0..<2 where app.keyboards.count > 0 {
                    let cancel = app.buttons.matching(NSPredicate(format: "label ==[c] 'Cancel'")).firstMatch
                    if cancel.exists { cancel.tap() }
                    pause(0.8)
                }
            }
        }
        // Back to Workspaces from the browser with its keyboard up.
        backToBrowser(app)
        if raiseBrowserKeyBar(app, "\(look)-bar-8-workspaces") {
            let back = app.buttons.matching(NSPredicate(format: "label ==[c] 'Back' OR label ==[c] 'Workspaces'")).firstMatch
            if back.waitForExistence(timeout: 5) { back.tap() }
            _ = app.tabBars.firstMatch.waitForExistence(timeout: 10)
            pause(1.5)
            checkBarGone(app, "\(look)-bar-8-workspaces", tab: nil)
        }
    }

    @MainActor
    private func browserKeyBarQuickSlide(_ look: String) throws {
        defer { attachStops() }
        let app = launch(look: look, start: "t-strip-docs", browser: "resize", extra: ["-devswitch.tabs.quickSlide", "dock"])
        XCTAssertTrue(app.descendants(matching: .any)["browser.stream"].firstMatch.waitForExistence(timeout: 30),
                      "\(look): the streamed page\n\(app.debugDescription)")
        pause(2.0)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        for (n, tab) in ["t-strip-long", "t-strip-zsh"].enumerated() {
            let label = "\(look)-slide-\(n + 1)-\(short(tab))"
            guard raiseBrowserKeyBar(app, label) else { continue }
            let s = strip.frame
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let cell = (app.frame.width - 32) / CGFloat(Self.order.count + 1)
            let index = CGFloat(Self.order.firstIndex(of: tab)!)
            origin.withOffset(CGVector(dx: app.frame.midX, dy: s.midY)).press(
                forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: 16 + (index + 0.5) * cell, dy: s.midY)),
                withVelocity: 400, thenHoldForDuration: 0.6)
            pause(1.0)
            waitActive(app, tab)
            checkBarGone(app, label, tab: tab)
            backToBrowser(app)
        }
    }

    @MainActor
    private func browserBesideTheTerminal(_ look: String) throws {
        defer { attachStops() }
        // The page focuses a field 2 s after it opens, blurs it 3 s later, six times.
        let app = launch(look: look, start: "t-strip-zsh", browser: "keyboard")
        checkDock(app, "\(look)-beside-0-zsh", tab: "t-strip-zsh")
        var rose: [String] = []
        let start = Date()
        while Date().timeIntervalSince(start) < 9 {
            if app.buttons["browser.key.done"].exists { rose.append("key bar at \(Int(Date().timeIntervalSince(start))) s") }
            if app.keyboards.count > 0 { rose.append("keyboard at \(Int(Date().timeIntervalSince(start))) s") }
            if !rose.isEmpty { break }
            pause(0.5)
        }
        shoot(app.screenshot(), "\(look)-beside-1-zsh-while-the-page-focuses")
        let beside = rose.isEmpty ? "ok" : "MISSING: the browser beside raised its " + rose.joined(separator: ", ") + " over the terminal"
        stops.append("\(look)-beside-1-zsh-while-the-page-focuses\t\(beside)\t-")
        XCTAssertTrue(rose.isEmpty, "\(look): the browser tab beside zsh raised its keyboard over the terminal: \(rose)")
        dismissKeyboard(app)
        checkDock(app, "\(look)-beside-2-zsh", tab: "t-strip-zsh")

        // The terminal's keyboard, then a swipe to the browser.
        let field = app.textViews["terminal.composer.field"]
        if field.waitForExistence(timeout: 5) {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
            shoot(app.screenshot(), "\(look)-beside-3-zsh-typing")
        }
        page(app, forward: true)
        waitActive(app, "t-strip-docs")
        pause(1.0)
        let terminalKeyboard = app.keyboards.count > 0 && !app.buttons["browser.key.done"].exists
        shoot(app.screenshot(), "\(look)-beside-4-browser")
        stops.append("\(look)-beside-4-browser\t\(terminalKeyboard ? "MISSING: the terminal's keyboard stayed over the browser" : "ok")\t-")
        XCTAssertFalse(terminalKeyboard, "\(look): the terminal's keyboard stayed up over the browser tab")
        // The browser's own keyboard and key bar still come on its Keyboard button.
        dismissKeyboard(app)
        let up = raiseBrowserKeyBar(app, "\(look)-beside-5-browser-keyboard")
        stops.append("\(look)-beside-5-browser-keyboard\t\(up ? "ok" : "MISSING: no key bar on the browser's Keyboard button")\t-")
        // And back to the terminal: it goes.
        page(app, forward: false)
        waitActive(app, "t-strip-zsh")
        checkBarGone(app, "\(look)-beside-6-zsh", tab: "t-strip-zsh")
    }

    /// On the browser tab: its Keyboard button, then the keyboard and the key bar (Hide Keyboard)
    /// up. Shot and kept as a stop.
    @MainActor
    @discardableResult
    private func raiseBrowserKeyBar(_ app: XCUIApplication, _ label: String) -> Bool {
        let done = app.buttons["browser.key.done"]
        if !done.exists {
            let button = app.buttons.matching(identifier: "browser.keyboard").allElementsBoundByIndex
                .first { $0.exists && app.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            guard let button else {
                XCTFail("\(label): no Keyboard button on the browser tab\n\(app.debugDescription)")
                return false
            }
            button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let up = done.waitForExistence(timeout: 8) && app.keyboards.firstMatch.waitForExistence(timeout: 3)
        dismissContinuousPathTip(app)
        shoot(app.screenshot(), "\(label)-0-browser-keyboard")
        XCTAssertTrue(up, "\(label): the browser's keyboard and key bar did not come up\n\(app.debugDescription)")
        return up
    }

    /// After a route away from the browser: no key bar of the browser's and no keyboard over the
    /// tab on screen; on a terminal its dock is whole and its composer takes typing, with no key
    /// bar over it.
    @MainActor
    private func checkBarGone(_ app: XCUIApplication, _ label: String, tab: String?) {
        let done = app.buttons["browser.key.done"]
        let deadline = Date().addingTimeInterval(3)
        while (done.exists || app.keyboards.count > 0), Date() < deadline { pause(0.25) }
        let bar = done.exists, keyboard = app.keyboards.count > 0
        let active = activeID(app) ?? "-"
        let place = tab.map { short($0) } ?? "workspaces"
        shoot(app.screenshot(), "\(label)-1-\(place)")
        // A keyboard the terminal's own composer holds is not the browser's: a terminal page left
        // while its composer had the keyboard can take it back on return (seen once on the 16e,
        // light). Typing then goes to the terminal, so only a keyboard it does not hold fails.
        var terminalHolds = false
        if keyboard, !bar, let tab, Self.terminals.contains(tab) {
            let field = app.textViews["terminal.composer.field"]
            let focus = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
            terminalHolds = field.exists && XCTWaiter().wait(for: [focus], timeout: 1) == .completed
        }
        var problems: [String] = []
        if bar { problems.append("the browser's key bar stayed") }
        if keyboard, !terminalHolds { problems.append("the keyboard stayed") }
        if let tab, active != tab { problems.append("active tab \(active), expected \(tab)") }
        let gone = problems.isEmpty ? (terminalHolds ? "ok (the terminal's composer holds the keyboard)" : "ok")
            : "MISSING: " + problems.joined(separator: "; ")
        stops.append("\(label)-1-\(place)\t\(gone)\t-")
        XCTAssertTrue(problems.isEmpty, "\(label): \(problems.joined(separator: "; "))")
        guard let tab, Self.terminals.contains(tab) else { return }
        checkDock(app, "\(label)-2-\(short(tab))-dock", tab: tab)
        // The terminal's composer takes typing, and no key bar of the browser's rides its keyboard.
        let field = app.textViews["terminal.composer.field"]
        guard field.waitForExistence(timeout: 5) else { return }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let focus = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
        let typing = XCTWaiter().wait(for: [focus], timeout: 5) == .completed
        if typing { field.typeText("ok") }
        pause(0.6)
        let typed = (field.value as? String)?.contains("ok") ?? false
        let barOverTerminal = done.exists
        shoot(app.screenshot(), "\(label)-3-\(short(tab))-typing")
        var missing: [String] = []
        if !typing { missing.append("the field did not take the keyboard") }
        if !typed { missing.append("the text did not reach the field") }
        if barOverTerminal { missing.append("the browser's key bar over the terminal's keyboard") }
        let verdict = missing.isEmpty ? "ok" : "MISSING: " + missing.joined(separator: "; ")
        stops.append("\(label)-3-\(short(tab))-typing\t\(verdict)\t-")
        XCTAssertEqual(verdict, "ok", "\(label): the terminal's composer")
        // Leave the draft empty and the keyboard down for the next route.
        if typed { for _ in 0..<2 { field.typeText(XCUIKeyboardKey.delete.rawValue) } }
        dismissKeyboard(app)
    }

    /// Back on the browser tab (a chip), its keyboard down.
    @MainActor
    private func backToBrowser(_ app: XCUIApplication) {
        dismissKeyboard(app)
        if activeID(app) != "t-strip-docs" {
            tapChip(app, "t-strip-docs")
            waitActive(app, "t-strip-docs")
        }
        pause(1.0)
    }

    /// The New Tab menu, from the strip's New Tab button (a tap, so the tab on screen stays): at
    /// its own frame, else where the chips' live offset puts it (iOS 27.2 can leave the strip's
    /// frames where the row rested before, `tapChip`).
    @MainActor
    private func openNewTabMenu(_ app: XCUIApplication, keepingBrowserKeyBar: Bool = false) -> Bool {
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        let button = app.buttons["tabs.strip.new"].firstMatch
        guard button.waitForExistence(timeout: 5) else {
            XCTFail("no New Tab button\n\(app.debugDescription)")
            return false
        }
        // Inside the strip only: the chip's own frame can lie past the strip's trailing end, and a
        // tap clamped to the screen's edge there opened the grid (Tabs) instead (17 Pro Max,
        // 2026-12-05). The chip is held at the strip's trailing end with its "+" in view
        // (`PagedTabStrip.newTabPeek`), so that end is the last place tried.
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch.frame
        var frames = [button.frame]
        if let active = chips(app).first(where: { $0.isSelected }) {
            frames.insert(button.frame.offsetBy(dx: app.frame.midX - active.frame.midX, dy: 0), at: 0)
        }
        var points = frames.compactMap { f -> CGPoint? in
            guard strip.width > 0 else { return CGPoint(x: f.midX, y: f.midY) }
            let x = min(max(f.midX, strip.minX + Self.stripEdge), strip.maxX - 12)
            return f.maxX > strip.minX + Self.stripEdge ? CGPoint(x: x, y: strip.midY) : nil
        }
        if strip.width > 0 { points.append(CGPoint(x: strip.maxX - 16, y: strip.midY)) }
        for point in points where !menu.exists {
            // A miss that went through the grid let the browser's key bar go there (#74696): it is
            // raised again, so the new tab is what has to take it down.
            if keepingBrowserKeyBar, !app.buttons["browser.key.done"].exists {
                let key = app.buttons.matching(identifier: "browser.keyboard").allElementsBoundByIndex
                    .first { $0.exists && app.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
                key?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                _ = app.buttons["browser.key.done"].waitForExistence(timeout: 5)
            }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
            _ = menu.waitForExistence(timeout: 2)
            // A tap that opened the grid instead: back to the page before the next point.
            let done = app.buttons["tabs.overview.done"]
            if !menu.exists, done.exists {
                done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                pause(1.2)
            }
        }
        if !menu.exists { XCTFail("the New Tab menu did not open\n\(app.debugDescription)") }
        return menu.exists
    }

    /// The keyboard's first-use "slide to type" card, when it shows.
    @MainActor
    private func dismissContinuousPathTip(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.5), button.isHittable {
                button.tap()
                pause(0.8)
                return
            }
        }
    }

    // MARK: The dock

    /// The dock on the page shown now: every control there, inside the window, reached by a touch and drawn.
    @MainActor
    @discardableResult
    private func checkDock(_ app: XCUIApplication, _ label: String, tab: String?) -> Bool {
        let field = app.textViews["terminal.composer.field"]
        let compose = app.buttons["terminal.key.composer"]
        let control = app.buttons["terminal.key.control"]
        let present = field.waitForExistence(timeout: 10)
        _ = control.waitForExistence(timeout: 2)
        // The landing settles (a slide's last frames, a zoom).
        pause(1.0)
        let probe = app.descendants(matching: .any).matching(identifier: "terminal.dock.probe")
        let probeValues = probe.allElementsBoundByIndex.map { $0.value as? String ?? "-" }
        let counts = [app.textViews.matching(identifier: "terminal.composer.field").count,
                      app.buttons.matching(identifier: "terminal.key.composer").count,
                      app.buttons.matching(identifier: "terminal.key.control").count]
        let hittable = (field: field.exists && field.isHittable, compose: compose.exists && compose.isHittable,
                        control: control.exists && control.isHittable)
        let window = app.windows.firstMatch.frame
        let shot = app.screenshot()
        shoot(shot, label)
        var problems: [String] = []
        if !present { problems.append("no composer field") }
        if counts.max() ?? 0 > 1 { problems.append("more than one dock exposed \(counts)") }
        // A finger on the key row and on the composer reaches the dock of the page on screen,
        // as the page itself hit-tests them (nothing drawn over them takes the touch).
        let pages = probeValues.joined(separator: " || ").components(separatedBy: " || ")
        if probeValues.isEmpty {
            problems.append("no dock probe")
        } else if !pages.contains(where: { $0.contains("touchKeyRow=dock") && $0.contains("touchComposer=dock") }) {
            let touches = pages.map { line in
                line.split(separator: " ").filter { $0.hasPrefix("page=") || $0.hasPrefix("touch") }.joined(separator: " ")
            }
            problems.append("a touch on the dock reaches no page's dock [\(touches.joined(separator: "; "))]")
        }
        var spreads = (key: -1.0, composer: -1.0)
        if field.exists, control.exists {
            for (name, frame) in [("field", field.frame), ("control", control.frame)] where !window.insetBy(dx: -1, dy: -1).contains(frame) {
                problems.append("\(name) outside the window \(frame)")
            }
            func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -window.minX, dy: -window.minY) }
            let bounds = CGRect(origin: .zero, size: window.size)
            let key = local(control.frame).insetBy(dx: control.frame.width * 0.15, dy: control.frame.height * 0.2).intersection(bounds)
            let composer = local(field.frame).insetBy(dx: -2, dy: -2).intersection(bounds)
            if !key.isEmpty, !composer.isEmpty {
                spreads = ((try? Self.lumaSpread(shot.image, in: key)) ?? -1, (try? Self.lumaSpread(shot.image, in: composer)) ?? -1)
                if let crop = try? Self.crop(shot.image, to: local(control.frame).union(composer).insetBy(dx: -12, dy: -12).intersection(bounds)) {
                    shoot(crop, "\(label)-dock")
                }
            }
            if spreads.key <= 40 { problems.append("Control key not drawn (spread \(Int(spreads.key)))") }
            if spreads.composer <= 40 { problems.append("composer not drawn (spread \(Int(spreads.composer)))") }
        }
        let active = activeID(app) ?? "-"
        if let tab, active != tab { problems.append("active tab \(active), expected \(tab)") }
        let verdict = problems.isEmpty ? "ok" : "MISSING: " + problems.joined(separator: "; ")
        let facts = "\(label): \(verdict)\n active \(active); counts \(counts); hittable field \(hittable.field) compose \(hittable.compose) control \(hittable.control)\n field \(field.exists ? "\(field.frame)" : "-") control \(control.exists ? "\(control.frame)" : "-") window \(window)\n spreads key \(Int(spreads.key)) composer \(Int(spreads.composer))\n probe \(probeValues)"
        let note = XCTAttachment(string: facts)
        note.name = "\(label)-facts"
        note.lifetime = .keepAlways
        add(note)
        print("CMUX_TAB_DOCK \(facts.replacingOccurrences(of: "\n", with: " |"))")
        stops.append("\(label)\t\(verdict)\t\(probeValues.first ?? "-")")
        if !problems.isEmpty {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "\(label)-tree"
            tree.lifetime = .keepAlways
            add(tree)
        }
        XCTAssertTrue(problems.isEmpty, "\(label): the key row and the composer are there: \(problems.joined(separator: "; "))")
        return problems.isEmpty
    }

    // MARK: Helpers

    @MainActor
    private func attachStops() {
        let table = XCTAttachment(string: stops.joined(separator: "\n"))
        table.name = "stops"
        table.lifetime = .keepAlways
        add(table)
    }

    @MainActor
    private func launch(look: String, start: String, states: String = TerminalTabDockUITests.serverConnecting, all: String = "attached",
                        script: String = "", browser: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        if let browser { app.launchEnvironment["CMUX_MOBILE_DEMO_STREAMED_BROWSER"] = browser }
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_TAB"] = start
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] = all
        app.launchEnvironment["CMUX_MOBILE_DEMO_TAB_STATES"] = states
        if !script.isEmpty { app.launchEnvironment["CMUX_MOBILE_DEMO_TAB_SCRIPT"] = script }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-tabs", "-cmux-dock-probe",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.settings.horizontalTabs", "<true/>"] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 30), "\(look): the strip\n\(app.debugDescription)")
        return app
    }

    private func short(_ tab: String) -> String {
        switch tab {
        case "t-strip-solo": "server"
        default: tab.replacingOccurrences(of: "t-strip-", with: "")
        }
    }

    /// A drag on the strip past half a chip: the next (or previous) tab.
    @MainActor
    private func page(_ app: XCUIApplication, forward: Bool) {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: forward ? -150 : 150, dy: 0)),
                     withVelocity: 300, thenHoldForDuration: 0.3)
    }

    /// Waits up to 4 s for `id` to be the active chip, then for the landing to settle.
    @MainActor
    private func waitActive(_ app: XCUIApplication, _ id: String) {
        let deadline = Date().addingTimeInterval(4)
        while activeID(app) != id, Date() < deadline { pause(0.25) }
        pause(0.8)
    }

    @MainActor
    private func roundTrip(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackgroundSuspended, timeout: 6) || app.wait(for: .runningBackground, timeout: 2)
        pause(1.0)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        pause(1.0)
    }

    @MainActor
    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.count > 0 else { return }
        // The browser's key bar's Hide Keyboard, else the terminal's keyboard key, by its point:
        // XCUITest calls every dock key unhittable (cmux#74743).
        let done = app.buttons["browser.key.done"]
        let key = app.descendants(matching: .any)["terminal.key.keyboard"]
        if done.exists {
            done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else if key.exists {
            key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        pause(0.6)
    }

    /// Chip `id`, whatever its element type (the active chip carries its tab's menu).
    @MainActor
    private func chip(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "tabs.strip.chip.\(id)").firstMatch
    }

    /// The strip's chips drawn now, read from one snapshot of the strip.
    @MainActor
    private func chips(_ app: XCUIApplication) -> [XCUIElementSnapshot] {
        guard let root = try? app.descendants(matching: .any)["tabs.strip"].snapshot() else { return [] }
        return Self.nodes(root) { $0.hasPrefix("tabs.strip.chip.") }
    }

    /// The nodes under `root` whose identifier passes `keep`.
    private static func nodes(_ root: XCUIElementSnapshot, _ keep: (String) -> Bool) -> [XCUIElementSnapshot] {
        var found: [XCUIElementSnapshot] = []
        func walk(_ node: XCUIElementSnapshot) {
            if keep(node.identifier) { found.append(node) }
            node.children.forEach(walk)
        }
        walk(root)
        return found
    }

    /// `span` less the parts inside each of `blockers` (x ranges).
    static func reachable(_ span: ClosedRange<CGFloat>, minus blockers: [ClosedRange<CGFloat>]) -> [ClosedRange<CGFloat>] {
        var pieces = [span]
        for block in blockers {
            pieces = pieces.flatMap { piece -> [ClosedRange<CGFloat>] in
                guard piece.overlaps(block) else { return [piece] }
                var kept: [ClosedRange<CGFloat>] = []
                if piece.lowerBound < block.lowerBound { kept.append(piece.lowerBound...block.lowerBound) }
                if block.upperBound < piece.upperBound { kept.append(block.upperBound...piece.upperBound) }
                return kept
            }
        }
        return pieces
    }

    /// Where to tap the grid's card titled `title`, scrolled into view first: the point a little
    /// below and left of its close button. The cards' own accessibility frames are the zoom's,
    /// scaled and moved (iOS 27.2), but each card's close button sits at its card's top right.
    @MainActor
    private func gridCard(_ app: XCUIApplication, _ title: String) -> CGPoint? {
        let label = "\(title), tab"
        guard app.buttons.matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch.waitForExistence(timeout: 5) else { return nil }
        // Between the grid's header and its bottom bar.
        let top: CGFloat = 130, bottom = app.frame.height - 170
        for _ in 0..<6 {
            guard let root = try? app.snapshot() else { return nil }
            var close: CGRect?
            func walk(_ node: XCUIElementSnapshot) {
                if close != nil { return }
                if node.children.contains(where: { $0.elementType == .button && $0.label.caseInsensitiveCompare(label) == .orderedSame }),
                   let mark = node.children.first(where: { $0.identifier == "xmark" }) {
                    close = mark.frame
                    return
                }
                node.children.forEach(walk)
            }
            walk(root)
            guard let mark = close else { return nil }
            let point = CGPoint(x: mark.midX - 70, y: mark.minY + 110)
            if point.y > top, point.y < bottom { return point }
            // Drag the grid by the distance to its middle, held at the end so it does not fling.
            let move = max(-400, min(400, point.y - (top + bottom) / 2))
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: (top + bottom) / 2 + move / 2))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -move)), withVelocity: 250, thenHoldForDuration: 0.4)
            pause(0.8)
        }
        return nil
    }

    @MainActor
    private func activeID(_ app: XCUIApplication) -> String? {
        chips(app).first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    /// Taps chip `id` where a finger reaches it now. iOS 27.2 can leave the chips' accessibility
    /// frames where the row rested before, all by the same amount, so they are placed from the
    /// active chip, which rests in the middle (PagedTabStripUITests.liveFrame). The tap lands on
    /// the part of the chip inside the strip that the active chip and the New Tab button do not
    /// cover (on a narrow phone New Tab sits over the next chips), away from the strip's faded
    /// edges (on the 16e a tap 19 pt inside the leading edge selected nothing). A chip with no
    /// such part, or a tap that did not make it the active tab, is reached by paging toward it.
    @MainActor
    private func tapChip(_ app: XCUIApplication, _ id: String) {
        for _ in 0..<8 {
            if let root = try? app.descendants(matching: .any)["tabs.strip"].snapshot() {
                let chips = Self.nodes(root) { $0.hasPrefix("tabs.strip.chip.") }
                if let target = chips.first(where: { $0.identifier == "tabs.strip.chip.\(id)" }),
                   let active = chips.first(where: { $0.isSelected }) {
                    if target.identifier == active.identifier { return }
                    let shift = app.frame.midX - active.frame.midX
                    let f = target.frame.offsetBy(dx: shift, dy: 0)
                    let strip = root.frame
                    var blockers = [active.frame.offsetBy(dx: shift, dy: 0)]
                    for new in Self.nodes(root, { $0 == "tabs.strip.new" }) {
                        blockers += [new.frame, new.frame.offsetBy(dx: shift, dy: 0)]
                    }
                    let lo = max(f.minX, strip.minX + Self.stripEdge), hi = min(f.maxX, strip.maxX - Self.stripEdge)
                    let pieces = lo < hi ? Self.reachable(lo...hi, minus: blockers.map { $0.minX...$0.maxX }) : []
                    if let best = pieces.max(by: { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }),
                       best.upperBound - best.lowerBound >= 18 {
                        let x = (best.lowerBound + best.upperBound) / 2
                        let note = XCTAttachment(string: "tap \(id) at x \(Int(x)) y \(Int(f.midY)); live \(f); own \(target.frame); strip \(strip); reachable \(pieces)")
                        note.name = "tap-\(id)"
                        note.lifetime = .keepAlways
                        add(note)
                        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: f.midY)).tap()
                        let deadline = Date().addingTimeInterval(1.5)
                        while activeID(app) != id, Date() < deadline { pause(0.25) }
                        if activeID(app) == id { return }
                        let missed = XCTAttachment(string: "tap \(id) at x \(Int(x)) selected nothing; paging toward it")
                        missed.name = "tap-\(id)-missed"
                        missed.lifetime = .keepAlways
                        add(missed)
                    }
                }
            }
            // Not where a finger reaches it: page toward it.
            let current = activeID(app).flatMap { Self.order.firstIndex(of: $0) } ?? 0
            page(app, forward: (Self.order.firstIndex(of: id) ?? 0) > current)
            pause(0.9)
        }
        XCTFail("chip \(id) never came where a finger reaches it")
    }

    /// The strip's faded ends, where a tap selects no chip.
    static let stripEdge: CGFloat = 24

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }

    @MainActor
    private func shoot(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func shoot(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static func crop(_ image: UIImage, to rect: CGRect) throws -> UIImage {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        return UIImage(cgImage: try XCTUnwrap(cg.cropping(to: pixels)), scale: image.scale, orientation: .up)
    }

    /// Max minus min Rec. 709 luma (0-255) of `rect` (points) in a screenshot.
    private static func lumaSpread(_ image: UIImage, in rect: CGRect) throws -> Double {
        let crop = try XCTUnwrap(try Self.crop(image, to: rect).cgImage)
        let width = crop.width, height = crop.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        let lumas = stride(from: 0, to: data.count, by: 4).map {
            0.2126 * Double(data[$0]) + 0.7152 * Double(data[$0 + 1]) + 0.0722 * Double(data[$0 + 2])
        }
        return (lumas.max() ?? 0) - (lumas.min() ?? 0)
    }
}
