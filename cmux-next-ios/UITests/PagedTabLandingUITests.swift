import XCTest

/// Landing on a tab of the paged strip changes nothing on screen (Aziz, 2026-12-01: "the tab content
/// shouldn't shift when i scroll to it"), and rolling past the last tab onto the New Tab chip opens
/// the chip's menu of new-tab kinds while the tab on screen stays as it was (Aziz, 2026-12-02).
///
/// The app's strip probe (`-cmux-strip-probe`, label `tabs.strip.probe`) says, for each landing,
/// whether the page landed on was already a live page when the swipe began. A page built only at
/// the landing replaces the picture the tab slid in as, which is the shift. Each landing is also
/// measured on screen: screenshots from the release on, each compared with the settled page; the
/// last one that still differs says when the page stopped changing (`CMUX_STRIP_SETTLE`).
///
/// Mock data: `CMUX_MOBILE_MOCK_STRIP=1` (see PagedTabStripUITests).
final class PagedTabLandingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testLandingDark() throws { try run(appearance: "dark") }

    @MainActor
    func testLandingLight() throws { try run(appearance: "light") }

    @MainActor
    func testNewTabNowDark() throws { try newTabNow(appearance: "dark") }

    @MainActor
    func testNewTabNowLight() throws { try newTabNow(appearance: "light") }

    /// A pick in the New Tab menu opens its tab at once, ready to type, while the Mac makes it
    /// (held 3 s here, `-cmux-mobile-mock-create-delay`); when the Mac's tab comes it takes the
    /// local tab's place and nothing on screen moves (Aziz, 2026-12-02: "no delay when they open
    /// a new tab"). Measured per kind: tap to usable (the new tab active with its input focused),
    /// when the Mac's tab took over (the chip's id leaves `pending-`), and how much of the screen
    /// changed across that moment (`CMUX_NEWTAB_NOW`). Then a chat prompt sent before the Mac's
    /// chat existed is sent to it (`CMUX_NEWTAB_NOW_BUFFER`).
    @MainActor
    private func newTabNow(appearance a: String) throws {
        let app = open(appearance: a, extra: ["-cmux-mobile-mock-create-delay", "\(Int(Self.createDelay))"])
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        // Above the keyboard, below the strip: the page and its composer or key row.
        let page = CGRect(x: 0, y: strip.frame.maxY + 4, width: app.frame.width, height: app.frame.height * 0.5 - strip.frame.maxY)
        for (n, option) in ["agent", "terminal", "browser"].enumerated() {
            let opened = rollToMenu(app, center: center, menu: menu)
            let row = app.buttons["tabs.newTabMenu.\(option)"]
            guard opened, row.exists else {
                XCTFail("the New Tab menu did not open for \(option)")
                continue
            }
            let picks = probePicks(app).count
            let tapped = Date()
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: row.frame.midX, dy: row.frame.midY)).tap()
            // Screenshots only (no element queries, which take hundreds of ms each) until the
            // Mac's tab is due, then the app's own clock says when its tab opened and bound.
            var frames: [(ms: Int, pixels: [UInt8])] = []
            var firstShot: UIImage?
            while Date().timeIntervalSince(tapped) < Self.createDelay + 2.5 {
                let image = XCUIScreen.main.screenshot().image
                let ms = Int(Date().timeIntervalSince(tapped) * 1000)
                if firstShot == nil, ms > 700 { firstShot = image }
                frames.append((ms, gray(image, region: page)))
            }
            let typing = app.keyboards.count > 0
            var pick: [String: Any]?
            let waited = Date()
            while pick?["bound"] == nil, Date().timeIntervalSince(waited) < 8 {
                let all = probePicks(app)
                if all.count > picks { pick = all.last }
                if pick?["bound"] == nil { pause(0.3) }
            }
            let local = pick?["opened"] as? String
            let real = pick?["bound"] as? String
            let activeMs = pick?["activeMs"] as? Double
            let mountedMs = pick?["mountedMs"] as? Double
            let boundMs = pick?["boundMs"] as? Double
            let rebuilt = pick?["pageRebuilt"] as? Bool
            // Frames well before and well after the bind (the app's clock and the test's differ by
            // the tap's delivery, tens of ms).
            let bindAt = Int(boundMs ?? 1e9)
            let before = frames.last { $0.ms < bindAt - 80 }
            let after = frames.filter { $0.ms > bindAt + 80 && $0.ms < bindAt + 1500 }
            let moved = before.map { b in after.map { frame in difference(frame.pixels, b.pixels) }.max() ?? 1 } ?? 1
            let around = frames.filter { abs($0.ms - bindAt) < 700 }.map { frame -> String in
                let d = before.map { b in difference(frame.pixels, b.pixels) } ?? 1
                return "\(frame.ms):\(String(format: "%.3f", d))"
            }
            let f = { (v: Double?) in v.map { String(format: "%.0f", $0) } ?? "-" }
            record("CMUX_NEWTAB_NOW appearance=\(a) option=\(option) local=\(local ?? "none") activeMs=\(f(activeMs)) pageMs=\(f(mountedMs)) keyboard=\(typing) real=\(real ?? "none") boundMs=\(f(boundMs)) pageRebuilt=\(rebuilt.map { "\($0)" } ?? "-") movedAtBind=\(String(format: "%.3f", moved)) frames=\(frames.count) around=\(around.joined(separator: ","))")
            if let firstShot {
                let shotA = XCTAttachment(image: firstShot)
                shotA.name = "landing-\(a)-newtab-\(n)-\(option)-local"
                shotA.lifetime = .keepAlways
                add(shotA)
            }
            shot(app, "\(a)-newtab-\(n)-\(option)-bound")
            XCTAssertTrue(local?.hasPrefix("pending-") ?? false, "\(option): its tab opened here at once")
            XCTAssertLessThanOrEqual(activeMs ?? 9999, 500, "\(option): the new tab was active within 0.5 s of the pick")
            XCTAssertLessThanOrEqual(max(activeMs ?? 9999, mountedMs ?? 9999), 500, "\(option): its page was up within 0.5 s")
            XCTAssertTrue(typing, "\(option): ready to type (the keyboard is up)")
            XCTAssertNotNil(real, "\(option): the Mac's tab took the local tab's place")
            XCTAssertGreaterThanOrEqual(boundMs ?? 0, Self.createDelay * 1000 - 100, "\(option): the Mac's tab came after the held create")
            XCTAssertEqual(rebuilt, false, "\(option): the page was not rebuilt when the Mac's tab took over")
            // The mock terminal plays a scripted shell; its page changes with its output either way.
            if option != "terminal" {
                XCTAssertLessThanOrEqual(moved, 0.02, "\(option): nothing on screen moved when the Mac's tab took over")
            }
            // Off the keyboard before the next roll.
            dismissKeyboard(app)
        }

        // A chat prompt sent before the Mac's chat existed goes to it.
        guard rollToMenu(app, center: center, menu: menu) else { return XCTFail("menu for the buffered prompt") }
        let picks = probePicks(app).count
        let tapped = Date()
        app.buttons["tabs.newTabMenu.agent"].tap()
        // The new chat's composer, the one with the keyboard: a neighboring agent tab's page is
        // live beside it (`tabs.liveNeighbors`) with a composer of its own.
        let field = app.textViews.matching(NSPredicate(format: "identifier == 'chat.composer.field' AND hasKeyboardFocus == true")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 2), "the new chat's composer")
        let prompt = "typed before the Mac made this chat"
        field.typeText(prompt)
        let send = app.buttons["Send"].firstMatch
        let sendable = send.waitForExistence(timeout: 2) && send.isEnabled
        if sendable { send.tap() }
        let sentMs = Int(Date().timeIntervalSince(tapped) * 1000)
        pause(0.4)
        shot(app, "\(a)-newtab-buffer-queued")
        var pick: [String: Any]?
        while pick?["bound"] == nil, Date().timeIntervalSince(tapped) < Self.createDelay + 8 {
            let all = probePicks(app)
            if all.count > picks { pick = all.last }
            if pick?["bound"] == nil { pause(0.3) }
        }
        let boundMs = pick?["boundMs"] as? Double
        pause(1.5)
        let shown = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", prompt)).count > 0
        let sentWhileLocal = boundMs.map { Double(sentMs) < $0 } ?? false
        record("CMUX_NEWTAB_NOW_BUFFER appearance=\(a) sendable=\(sendable) sentMs=\(sentMs) boundMs=\(boundMs.map { String(format: "%.0f", $0) } ?? "-") sentWhileLocal=\(sentWhileLocal) promptShown=\(shown) bound=\(pick?["bound"] as? String ?? "none")")
        shot(app, "\(a)-newtab-buffer-sent")
        XCTAssertTrue(sendable, "the new chat's Send")
        XCTAssertTrue(sentWhileLocal, "the prompt was sent before the Mac's chat existed")
        XCTAssertNotNil(boundMs, "the Mac's chat took over")
        XCTAssertTrue(shown, "the prompt is in the Mac's chat")
    }

    /// Diagnostic: how long a New Tab pick takes to open its tab, per kind, over many picks in one
    /// run (12 browser, 4 agent and 4 terminal, interleaved; agent and terminal are the control).
    /// Read from the app's own clock (`tabs.strip.probe`): pick to the opened tab active
    /// (`activeMs`) and to its page mounted (`pageMs`). No element query runs between a pick and
    /// 2 s after it. One line per pick: `CMUX_NEWTAB_REPEAT`.
    @MainActor
    func testNewTabNowRepeat() throws {
        let app = open(appearance: "light", extra: ["-cmux-mobile-mock-create-delay", "1"])
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        let order = (0 ..< 4).flatMap { _ in ["browser", "agent", "browser", "terminal", "browser"] }
        for (n, option) in order.enumerated() {
            dismissKeyboard(app)
            let row = app.buttons["tabs.newTabMenu.\(option)"]
            guard rollToMenu(app, center: center, menu: menu), row.exists else {
                XCTFail("the New Tab menu did not open for pick \(n) (\(option))")
                continue
            }
            let picks = probePicks(app).count
            let frame = row.frame
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
            pause(2.0)
            var pick: [String: Any]?
            let waited = Date()
            while pick?["mountedMs"] == nil, Date().timeIntervalSince(waited) < 5 {
                let all = probePicks(app)
                if all.count > picks { pick = all.last }
                if pick?["mountedMs"] == nil { pause(0.3) }
            }
            let f = { (v: Any?) in (v as? Double).map { String(format: "%.0f", $0) } ?? "-" }
            record("CMUX_NEWTAB_REPEAT n=\(n) option=\(option) activeMs=\(f(pick?["activeMs"])) pageMs=\(f(pick?["mountedMs"]))")
            XCTAssertNotNil(pick?["activeMs"], "pick \(n) (\(option)) opened no tab")
        }
    }

    /// `devswitch.tabs.newTabNow off`: a pick waits for the Mac's tab, as before (no local tab).
    @MainActor
    func testNewTabWaitsWithTheSwitchOff() throws {
        let app = open(appearance: "dark", extra: ["-cmux-mobile-mock-create-delay", "3", "-devswitch.tabs.newTabNow", "off"])
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15))
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        for (n, option) in ["agent", "terminal", "browser"].enumerated() {
            guard rollToMenu(app, center: center, menu: menu) else { XCTFail("menu for \(option)"); continue }
            let picks = probePicks(app).count
            app.buttons["tabs.newTabMenu.\(option)"].tap()
            pause(1.0)
            shot(app, "dark-switchoff-\(n)-\(option)-waiting")
            var pick: [String: Any]?
            let start = Date()
            while pick?["opened"] == nil, Date().timeIntervalSince(start) < 10 {
                let all = probePicks(app)
                if all.count > picks { pick = all.last }
                if pick?["opened"] == nil { pause(0.2) }
            }
            let opened = pick?["opened"] as? String
            let activeMs = pick?["activeMs"] as? Double
            record("CMUX_NEWTAB_SWITCH_OFF option=\(option) opened=\(opened ?? "none") activeMs=\(activeMs.map { String(format: "%.0f", $0) } ?? "-")")
            pause(0.8)
            shot(app, "dark-switchoff-\(n)-\(option)-opened")
            XCTAssertNotNil(opened, "\(option): the Mac's tab opened")
            XCTAssertFalse(opened?.hasPrefix("pending-") ?? true, "\(option): no local tab with the switch off")
            XCTAssertGreaterThanOrEqual(activeMs ?? 0, 2900, "\(option): the pick waited for the Mac")
            dismissKeyboard(app)
        }
    }

    /// How long the mock Mac takes to make a tab in the New Tab tests: long enough to type into
    /// the new tab before it exists on the Mac.
    private static let createDelay: TimeInterval = 6

    /// The Mac refuses a new terminal (`-cmux-mobile-mock-tab-fail`). Nothing is drawn over it: no
    /// card, alert or toast (Aziz, I37). The terminal opened here closes, and the tab it was picked
    /// over shows again. A refused chat keeps its page: NewChatRefusedUITests.
    @MainActor
    func testNewTabNowRefusedTerminalDark() throws { try newTabNowRefusedTerminal(appearance: "dark") }

    @MainActor
    func testNewTabNowRefusedTerminalLight() throws { try newTabNowRefusedTerminal(appearance: "light") }

    @MainActor
    private func newTabNowRefusedTerminal(appearance a: String) throws {
        let app = open(appearance: a, extra: ["-cmux-mobile-mock-create-delay", "2", "-cmux-mobile-mock-tab-fail", "The Mac is busy."])
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15))
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(rollToMenu(app, center: center, menu: menu), "menu")
        // The tab the terminal is picked over (the flings to the menu page through the tabs).
        let before = activeID(app)
        app.buttons["tabs.newTabMenu.terminal"].tap()
        var local: String?
        let start = Date()
        while local == nil, Date().timeIntervalSince(start) < 1.5 {
            local = activeID(app).flatMap { $0.hasPrefix("pending-") ? $0 : nil }
            if local == nil { pause(0.05) }
        }
        // Closed: its chip is gone and a tab the Mac has shows.
        var closed = false
        while !closed, Date().timeIntervalSince(start) < 8 {
            let chipGone = local.map { !app.buttons["tabs.strip.chip.\($0)"].exists } ?? false
            closed = chipGone && (activeID(app).map { !$0.hasPrefix("pending-") } ?? false)
            if !closed { pause(0.1) }
        }
        pause(0.8)
        dismissKeyboard(app)
        shot(app, "\(a)-newtab-refused-terminal")
        let card = app.descendants(matching: .any)["newTabNow.failure"]
        let reasons = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "busy")).count
        record("CMUX_NEWTAB_NOW_REFUSED appearance=\(a) local=\(local ?? "none") closed=\(closed) back=\(activeID(app) ?? "none") "
            + "card=\(card.exists) alerts=\(app.alerts.count) reasonTexts=\(reasons)")
        XCTAssertNotNil(local, "the terminal opened at once, before the Mac answered")
        XCTAssertTrue(closed, "the refused terminal closed\n\(app.debugDescription)")
        if let before { XCTAssertEqual(activeID(app), before, "the tab it was picked over shows again") }
        XCTAssertFalse(card.exists, "no card")
        XCTAssertEqual(app.alerts.count, 0, "no alert")
        XCTAssertEqual(reasons, 0, "no toast with the Mac's reason")
    }

    /// Flings past the last tab until the New Tab chip's menu shows.
    private func rollToMenu(_ app: XCUIApplication, center: XCUICoordinate, menu: XCUIElement) -> Bool {
        var tries = 0
        // Every pane's tabs come before the New Tab chip (nine, and each pick adds one).
        while !menu.exists, tries < 16 {
            _ = fling(center)
            _ = menu.waitForExistence(timeout: 1.2)
            tries += 1
        }
        return menu.exists
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.count > 0 else { return }
        // The address field's Cancel (the Tabs button while editing), the terminal's keyboard key.
        let cancel = app.buttons["Cancel"].firstMatch
        let key = app.descendants(matching: .any)["terminal.key.keyboard"]
        if cancel.exists, cancel.isHittable { cancel.tap() } else if key.exists, key.isHittable { key.tap() }
        pause(0.4)
    }

    @MainActor
    private func run(appearance a: String) throws {
        let app = open(appearance: a)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        shot(app, "\(a)-00-rest")
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let region = CGRect(x: 0, y: strip.frame.maxY + 8, width: app.frame.width, height: app.frame.height * 0.72 - strip.frame.maxY)

        // Each tab in turn, across the three panes: agent, agent, terminal, page, terminal, then the
        // second pane's terminal and the third pane's two.
        let order = ["t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long",
                     "t-strip-solo", "t-strip-tests", "t-strip-git"]
        let kinds = ["t-strip-ho": "agent", "t-strip-greeting": "agent", "t-strip-zsh": "terminal",
                     "t-strip-docs": "browser", "t-strip-long": "terminal", "t-strip-solo": "terminal",
                     "t-strip-tests": "terminal", "t-strip-git": "terminal"]
        for (step, id) in order.enumerated() {
            let released = fling(center)
            let settle = measureSettle(app, region: region, from: released)
            let kind = kinds[id] ?? "?"
            record("CMUX_STRIP_SETTLE appearance=\(a) tab=\(id) kind=\(kind) lastChangeMs=\(settle.lastChangeMs) samples=\(settle.samples)")
            shot(app, "\(a)-\(String(format: "%02d", step + 1))-landed-\(id)")
            XCTAssertEqual(activeID(app), id, "each fling pages one tab")
            let landing = lastLanding(app)
            record("CMUX_STRIP_LANDING appearance=\(a) tab=\(id) \(landing.map { "\($0)" } ?? "none")")
            XCTAssertEqual(landing?["id"] as? String, id, "the probe saw the landing on \(id)")
            XCTAssertEqual(landing?["liveBeforeSwipe"] as? Bool, true,
                           "\(id) (\(kind)) slid in as its own live page, not a picture swapped at the landing")
            // Agent and page tabs must have stopped changing by the end of the slide (about
            // 0.6 s). The mock terminals play a scripted session (ls, git log, a build), so their
            // pixels keep changing with their output, before and after the fix alike: they are
            // measured, and their landing is checked by the probe above.
            if kind != "terminal" {
                XCTAssertLessThanOrEqual(settle.lastChangeMs, 750, "\(id) (\(kind)) kept changing after the slide ended")
            }
        }

        // Past the last tab: the strip rolls onto the New Tab chip, the chip opens its menu, and the
        // tab on screen stays exactly as it was (Aziz, 2026-12-02: "I prefer it to preserve the
        // current tab, but once we roll to the new tab chip, the new tab chip surfaces a menu").
        let lastTab = activeID(app)
        let lower = CGRect(x: 0, y: app.frame.height * 0.52, width: app.frame.width, height: app.frame.height * 0.3)
        // The last tab is the third pane's terminal, which may still be playing its scripted
        // session (ls, git log, a build): wait for it to finish, so only the strip's own effect
        // on the page is measured.
        let still = waitStill(app, region: lower, timeout: 12)
        let before = XCUIScreen.main.screenshot().image
        let released = fling(center)
        var frames: [UIImage] = []
        while Date().timeIntervalSince(released) < 1.2 { frames.append(XCUIScreen.main.screenshot().image) }
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        let shown = menu.waitForExistence(timeout: 3)
        let shownMs = Int(Date().timeIntervalSince(released) * 1000)
        // Below the menu: the tab on screen, compared with the screen before the fling.
        let menuRegion = shown ? CGRect(x: 0, y: max(lower.minY, menu.frame.maxY + 12), width: app.frame.width,
                                    height: max(40, app.frame.height * 0.82 - max(lower.minY, menu.frame.maxY + 12))) : lower
        let base = gray(before, region: menuRegion)
        let moved = frames.map { difference(gray($0, region: menuRegion), base) }.max() ?? 1
        record("CMUX_STRIP_NEWTAB_MENU appearance=\(a) shown=\(shown) atMs=\(shownMs) kept=\(lastTab ?? "none") still=\(still) maxMoved=\(String(format: "%.3f", moved)) landing=\(lastLanding(app).map { "\($0)" } ?? "none")")
        shot(app, "\(a)-06-new-tab-menu")
        XCTAssertTrue(shown, "rolling onto the New Tab chip opens its menu\n\(app.debugDescription)")
        if still {
            XCTAssertLessThanOrEqual(moved, 0.02, "the tab on screen did not move while the strip rolled onto the New Tab chip")
        }
        let landing = lastLanding(app)
        XCTAssertEqual(landing?["newTab"] as? Bool, true, "the last landing was the New Tab chip")
        XCTAssertEqual(landing?["liveBeforeSwipe"] as? Bool, true, "nothing on screen was built for the New Tab landing")

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.newTabMenu.'"))
        let options = rows.allElementsBoundByIndex.map { $0.identifier.replacingOccurrences(of: "tabs.newTabMenu.", with: "") }
        record("CMUX_STRIP_NEWTAB_ROWS \(options)")

        // Dismissed: a tap outside the menu closes it; the strip rolls back and the tab is untouched.
        if shown {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.93)).tap()
            let gone = waitGone(menu, timeout: 3)
            pause(0.8)
            let after = difference(gray(XCUIScreen.main.screenshot().image, region: menuRegion), base)
            record("CMUX_STRIP_NEWTAB_DISMISS appearance=\(a) gone=\(gone) active=\(activeID(app) ?? "none") moved=\(String(format: "%.3f", after))")
            shot(app, "\(a)-07-menu-dismissed")
            XCTAssertTrue(gone, "a tap outside closes the New Tab menu")
            XCTAssertEqual(activeID(app), lastTab, "dismissing the menu leaves the tab on screen active")
            if still { XCTAssertLessThanOrEqual(after, 0.02, "dismissing the menu leaves the tab on screen untouched") }
        }

        // Each kind: roll to the chip, pick it, and the tab it makes opens (the kinds that ask first
        // open their sheet instead; they are recorded and closed).
        let direct = ["agent", "terminal", "browser"]
        for (n, option) in (options.filter { direct.contains($0) } + options.filter { !direct.contains($0) }).enumerated() {
            var tries = 0
            while !menu.exists, tries < 8 {
                _ = fling(center)
                _ = menu.waitForExistence(timeout: 1.2)
                tries += 1
            }
            let row = app.buttons["tabs.newTabMenu.\(option)"]
            guard menu.exists, row.exists else {
                record("CMUX_STRIP_NEWTAB_OPTION appearance=\(a) option=\(option) menu=false")
                XCTFail("the New Tab menu did not open for \(option)")
                continue
            }
            let from = activeID(app)
            let picks = probePicks(app).count
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: row.frame.midX, dy: row.frame.midY)).tap()
            // The app's own clock (the probe): XCUI queries take hundreds of ms each on the fleet.
            var pick: [String: Any]?
            let tapped = Date()
            while Date().timeIntervalSince(tapped) < 10 {
                let all = probePicks(app)
                if all.count > picks, let last = all.last, last["opened"] != nil { pick = last; break }
                pause(0.2)
            }
            let opened = pick?["opened"] as? String
            let ms = (pick?["activeMs"] as? Double).map { Int($0) } ?? -1
            pause(0.9)
            record("CMUX_STRIP_NEWTAB_OPTION appearance=\(a) option=\(option) from=\(from ?? "none") opened=\(opened ?? "none") ms=\(ms) menuClosed=\(!menu.exists)")
            shot(app, "\(a)-08-\(n)-picked-\(option)")
            // A new browser tab opens with its address field up; off it before the next roll.
            dismissKeyboard(app)
            XCTAssertFalse(menu.exists, "picking \(option) closes the menu")
            if direct.contains(option) {
                XCTAssertNotNil(opened, "\(option) made its tab and it is the active one")
            } else if opened == nil {
                // A sheet (choose an agent, Screen Sharing): close it to go on.
                for label in ["Cancel", "Close", "Done"] where app.buttons[label].exists {
                    app.buttons[label].firstMatch.tap()
                    break
                }
                if app.sheets.count > 0 || app.otherElements["PopoverDismissRegion"].exists { app.swipeDown() }
                pause(1.0)
            }
        }

        // Back from the last tab: the drag the other way lands on a live page too.
        let back = fling(center, dx: 120)
        let backSettle = measureSettle(app, region: region, from: back)
        record("CMUX_STRIP_SETTLE appearance=\(a) tab=back kind=back lastChangeMs=\(backSettle.lastChangeMs) samples=\(backSettle.samples)")
        shot(app, "\(a)-08-back")
        XCTAssertEqual(lastLanding(app)?["liveBeforeSwipe"] as? Bool, true, "paging back lands on a live page")
        record("CMUX_STRIP_PROBE appearance=\(a) \(probeText(app))")
    }

    // MARK: Helpers

    @MainActor
    private func open(appearance: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-strip-probe",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"] + extra
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    /// A quick fling of the strip (one page); returns when the finger lifted.
    private func fling(_ center: XCUICoordinate, dx: CGFloat = -120) -> Date {
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: dx, dy: 0)),
                     withVelocity: 2000, thenHoldForDuration: 0)
        return Date()
    }

    /// Screenshots from the release for 1.4 s, each compared with the page 2 s after the release:
    /// when the page last differed from where it settled (ms after the release) and every sample.
    private func measureSettle(_ app: XCUIApplication, region: CGRect, from released: Date) -> (lastChangeMs: Int, samples: String) {
        var shots: [(ms: Int, pixels: [UInt8])] = []
        while Date().timeIntervalSince(released) < 1.4 {
            let image = XCUIScreen.main.screenshot().image
            shots.append((Int(Date().timeIntervalSince(released) * 1000), gray(image, region: region)))
        }
        let wait = 2.0 - Date().timeIntervalSince(released)
        if wait > 0 { pause(wait) }
        let final = gray(XCUIScreen.main.screenshot().image, region: region)
        var last = 0
        var samples: [String] = []
        for s in shots {
            let d = difference(s.pixels, final)
            samples.append("\(s.ms):\(String(format: "%.3f", d))")
            if d > 0.02 { last = s.ms }
        }
        return (last, samples.joined(separator: ","))
    }

    private static let grid = (w: 45, h: 90)

    /// The region at 45x90 in gray.
    private func gray(_ image: UIImage, region: CGRect) -> [UInt8] {
        guard let cg = image.cgImage else { return [] }
        let s = image.scale
        let crop = CGRect(x: region.minX * s, y: region.minY * s, width: region.width * s, height: region.height * s).integral
        guard let part = cg.cropping(to: crop) else { return [] }
        let (w, h) = Self.grid
        var data = [UInt8](repeating: 0, count: w * h)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? data : []
    }

    /// The region shows the same thing twice 0.3 s apart (no scripted output playing in it).
    /// Waits until `region` stops changing for a second (up to `timeout`).
    private func waitStill(_ app: XCUIApplication, region: CGRect, timeout: TimeInterval) -> Bool {
        let start = Date()
        var stillSince: Date?
        var last = gray(XCUIScreen.main.screenshot().image, region: region)
        while Date().timeIntervalSince(start) < timeout {
            pause(0.25)
            let now = gray(XCUIScreen.main.screenshot().image, region: region)
            if difference(now, last) <= 0.02 {
                if stillSince == nil { stillSince = Date() }
                if let since = stillSince, Date().timeIntervalSince(since) >= 1.0 { return true }
            } else {
                stillSince = nil
            }
            last = now
        }
        return false
    }

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let start = Date()
        while element.exists, Date().timeIntervalSince(start) < timeout { pause(0.05) }
        return !element.exists
    }

    /// The share of cells that differ by more than 12 levels.
    private func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        let differing = zip(a, b).filter { abs(Int($0) - Int($1)) > 12 }.count
        return Double(differing) / Double(a.count)
    }

    private func probeText(_ app: XCUIApplication) -> String {
        let probe = app.descendants(matching: .any)["tabs.strip.probe"]
        return probe.exists ? probe.label : "{}"
    }

    private func lastLanding(_ app: XCUIApplication) -> [String: Any]? {
        guard let data = probeText(app).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let landings = object["landings"] as? [[String: Any]] else { return nil }
        return landings.last
    }

    /// The New Tab picks the app's probe timed (`StripLandingLog.Pick`).
    private func probePicks(_ app: XCUIApplication) -> [[String: Any]] {
        guard let data = probeText(app).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return object["picks"] as? [[String: Any]] ?? []
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    /// The measurements, kept as a text attachment too (the fleet step exports attachments, not
    /// the runner's console).
    private var lines: [String] = []

    private func record(_ line: String) {
        print(line)
        lines.append(line)
    }

    override func tearDown() {
        if !lines.isEmpty {
            let a = XCTAttachment(string: lines.joined(separator: "\n"))
            a.name = "landing-measurements"
            a.lifetime = .keepAlways
            add(a)
        }
        super.tearDown()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("CMUX_STRIP_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "landing-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
