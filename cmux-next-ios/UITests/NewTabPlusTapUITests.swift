import QuartzCore
import XCTest

/// Every tap on the + at the top of a workspace page opens the New Tab menu (Aziz, 2026-12-04, on a
/// browser tab scrolled down a long page: "the + button at the top is sometimes unresponsive and does
/// nothing. sometimes it works and scrolls there then shows me the options while other times it
/// doesn't react to me"). The + is the New Tab chip peeking in at the paged strip's trailing edge
/// (`PagedTabStrip.newTabPeek`); a tap on it rolls the row to it and opens its menu.
///
/// For each tab kind the strip shows (the terminal, the agent chat, and a long web page scrolled
/// down, light and dark; a file opens full screen, with no strip), 20 taps on the +, each at one of
/// these moments, sent as synthesized touches at exact offsets (XCTest's own taps wait for the app
/// to go idle, so they never land mid-animation):
/// - `rest`: the page and the strip at rest;
/// - `afterClose`: the menu open, a tap outside closes it, then the + while the row rolls back;
/// - `midScroll`: a flick on the page, then the + while the page still scrolls;
/// - `midSettle`: a short drag on the strip let go, then the + while the row springs back;
/// - `afterGrid`: Done on the tab grid, then the + while the page zooms back in.
///
/// And on the paged strip's mock workspace (`CMUX_MOBILE_MOCK_STRIP=1`), light and dark, 20 taps at
/// one more moment:
/// - `afterSwipe`: a fling on the page to the tab beside it (`ContentPaging`, cmux#75194), then the
///   + while the page and the row still settle on that tab, and after they rest. The swipe must
///   still land: once the menu closes, the strip rests on the tab the swipe went to.
///
/// Each moment runs at four delays after the touch before it; `afterClose`'s last, 1.5 s, is long
/// after everything settled, so it also shows the second touch of a record is delivered. A tap
/// passes when the menu (`tabs.newTabMenu`) is up within 3 s. Each miss attaches the screen
/// (`plus-<kind>-<n>-<moment>-miss`); every tap's row (moment, delay, the strip's value before and
/// after: its trace, how many touches its tap saw and what the last did, and the New Tab menu's
/// state) is attached as `plus-<kind>-taps` and printed as `CMUX_PLUS` lines.
///
///     scripts/ios-live/ios-live test test ui=NewTabPlusTapUITests video
final class NewTabPlusTapUITests: XCTestCase {
    static let tapCount = 20
    /// The paged strip at the top, whatever an earlier suite left in the simulator's defaults (a
    /// suite run before this one with the classic toolbar or the bottom bar left the strip off:
    /// the merged run of 2026-12-05 found Back, the title capsule and Tabs, and no strip).
    static let stripOn = ["-cmuxMobile.settings.horizontalTabs", "<true/>", "-devswitch.shell.toolbarPlacement", "top"]

    override func setUp() {
        // Every tap is its own record: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testTerminal() {
        let app = launchWorkspace("ws-terminal-idle")
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 30), "the terminal\n\(app.debugDescription)")
        taps(app, kind: "terminal")
    }

    @MainActor func testAgentChat() {
        let app = launchWorkspace("ws-agent-idle")
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 30), "the agent chat\n\(app.debugDescription)")
        taps(app, kind: "agent-chat")
    }

    @MainActor func testWebPageScrolled() { webPage("light") }
    @MainActor func testWebPageScrolledDark() { webPage("dark") }
    @MainActor func testAfterPageSwipe() { afterPageSwipe("light") }
    @MainActor func testAfterPageSwipeDark() { afterPageSwipe("dark") }

    @MainActor
    private func webPage(_ appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_BROWSER_URL"] = Self.longPage
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-browser-idle",
                                "-cmuxMobile.settings.appearance", appearance] + Self.stripOn
        app.launch()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 30), "the web page\n\(app.debugDescription)")
        pause(1.5)
        // Down the page, as in Aziz's screenshot: the rows pass under the top bar.
        web.swipeUp(velocity: .slow)
        web.swipeUp(velocity: .slow)
        pause(1.0)
        taps(app, kind: appearance == "dark" ? "web-page-dark" : "web-page")
    }

    /// The strip mock's first pane: agent chats, so a fling anywhere on the page turns it.
    static let swipeTabs = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting"]

    @MainActor
    private func afterPageSwipe(_ appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-term-no-intro",
                                "-cmuxMobile.settings.appearance", appearance] + Self.stripOn
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the strip workspace's row\n\(app.debugDescription)")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15),
                      "the strip workspace\n\(app.debugDescription)")
        taps(app, kind: appearance == "dark" ? "swipe-dark" : "swipe", moments: [.afterSwipe])
    }

    // MARK: The taps

    enum Moment: String, CaseIterable {
        case rest, afterClose, midScroll, midSettle, afterGrid, afterSwipe

        /// The moments of every tab kind's run (`afterSwipe` has its own, on the strip mock).
        static let common: [Moment] = [.rest, .afterClose, .midScroll, .midSettle, .afterGrid]

        /// Seconds from the end of the touch before it to the tap on the +.
        var delays: [Double] {
            switch self {
            case .rest: [0]
            case .afterClose: [0.15, 0.3, 0.6, 1.5]
            case .midScroll: [0.05, 0.15, 0.3, 0.5]
            case .midSettle: [0.08, 0.15, 0.3, 0.5]
            case .afterGrid: [0.15, 0.3, 0.5, 0.8]
            // From the fling's lift: the page turn's spring runs about 0.5 s.
            case .afterSwipe: [0.05, 0.15, 0.3, 0.6]
            }
        }
    }

    @MainActor
    private func taps(_ app: XCUIApplication, kind: String, moments: [Moment] = Moment.common) {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 30) else {
            return XCTFail("\(kind): the paged strip\n\(app.debugDescription)")
        }
        pause(1.5)
        guard let plus = plusPoint(app, strip) else {
            return XCTFail("\(kind): no New Tab chip in the strip\n\(app.debugDescription)")
        }
        shot(app, "plus-\(kind)-0-page")
        let screen = app.windows.firstMatch.frame
        // Read once, here: the tab grid hides the strip, and a query of it then fails the test.
        let stripFrame = strip.frame
        var rows: [String] = []
        var misses: [String] = []
        var shown = Set<Moment>()
        // `afterSwipe`: where the page is, among `swipeTabs`, and the way the next fling goes.
        var swipeAt = 0
        var swipeNext = 1
        for n in 0..<Self.tapCount {
            let moment = moments[n % moments.count]
            let delay = moment.delays[(n / moments.count) % moment.delays.count]
            guard prepare(app, strip, moment, plus: plus) else {
                let row = "\(n) \(moment.rawValue) +\(delay)s: SETUP (\(value(strip)))"
                rows.append(row)
                misses.append(row)
                note(kind, n, row)
                continue
            }
            let before = value(strip)
            var landing: String?
            if moment == .afterSwipe {
                if !(0..<Self.swipeTabs.count).contains(swipeAt + swipeNext) { swipeNext = -swipeNext }
                landing = Self.swipeTabs[swipeAt + swipeNext]
            }
            let touches = makeStrokes(moment, delay: delay, plus: plus, screen: screen, strip: stripFrame, app: app, n: n,
                                      next: swipeNext > 0)
            let gap = Touches.playInTurn(touches)
            let sent = gap != nil
            let menu = newTabMenu(app)
            let opened = sent && menu.waitForExistence(timeout: 3)
            let after = value(strip)
            // The swipe landed: once the menu closes, the strip rests on the tab it went to.
            var landed = ""
            if let landing {
                if opened {
                    pause(0.4)
                    shotOnce(app, kind, moment, &shown)
                } else {
                    shot(app, "plus-\(kind)-\(n)-\(moment.rawValue)-miss")
                }
                settle(app, strip)
                let id = activeID(app)
                let ok = id == landing
                // The tab the swipe went to, once the menu closed: the first two of the run.
                if ok, n < 2 { shot(app, "plus-\(kind)-\(n)-landed-\(landing)") }
                landed = " | swipe to \(landing): \(ok ? "landed" : "NOT LANDED, on \(id ?? "-")")"
                if ok {
                    swipeAt += swipeNext
                } else {
                    misses.append("\(n) swipe to \(landing) did not land (on \(id ?? "-"))")
                    shot(app, "plus-\(kind)-\(n)-\(moment.rawValue)-not-landed")
                    swipeAt = id.flatMap { Self.swipeTabs.firstIndex(of: $0) } ?? swipeAt
                }
            }
            let row = "\(n) \(moment.rawValue) +\(delay)s: \(opened ? "menu" : sent ? "MISS" : "NOT SENT") "
                + "(the + went down \(gap.map { String(format: "%.2f", $0) } ?? "-") s after the touch before it lifted) "
                + "| before [\(before)] | after [\(after)]\(landed)"
            rows.append(row)
            note(kind, n, row)
            if landing != nil {
                if !opened { misses.append(row) }
            } else if opened {
                if !shown.contains(moment) {
                    shown.insert(moment)
                    pause(0.4)
                    shot(app, "plus-\(kind)-\(moment.rawValue)-menu")
                }
            } else {
                misses.append(row)
                shot(app, "plus-\(kind)-\(n)-\(moment.rawValue)-miss")
            }
        }
        let summary = XCTAttachment(string: rows.joined(separator: "\n"))
        summary.name = "plus-\(kind)-taps"
        summary.lifetime = .keepAlways
        add(summary)
        XCTAssertTrue(misses.isEmpty, "\(kind): \(misses.count) of \(Self.tapCount) taps on the + opened no menu "
                      + "(or a swipe before one did not land):\n" + misses.joined(separator: "\n"))
    }

    /// The menu's screen, once per moment.
    @MainActor
    private func shotOnce(_ app: XCUIApplication, _ kind: String, _ moment: Moment, _ shown: inout Set<Moment>) {
        guard !shown.contains(moment) else { return }
        shown.insert(moment)
        shot(app, "plus-\(kind)-\(moment.rawValue)-menu")
    }

    /// The strip's selected chip, from one snapshot of the strip (ContentPagingUITests).
    @MainActor
    private func activeID(_ app: XCUIApplication) -> String? {
        guard let root = try? app.descendants(matching: .any)["tabs.strip"].snapshot() else { return nil }
        var found: String?
        func walk(_ node: XCUIElementSnapshot) {
            if found == nil, node.identifier.hasPrefix("tabs.strip.chip."), node.isSelected {
                found = node.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
            }
            node.children.forEach(walk)
        }
        walk(root)
        return found
    }

    /// Each moment's starting state: the menu open for `afterClose`, the grid up for `afterGrid`,
    /// else the page at rest with the menu closed.
    @MainActor
    private func prepare(_ app: XCUIApplication, _ strip: XCUIElement, _ moment: Moment, plus: CGPoint) -> Bool {
        let menu = newTabMenu(app)
        switch moment {
        case .afterClose:
            if menu.exists { return true }
            settle(app, strip)
            _ = Touches.play([Touches.tap(plus, at: 0)])
            return menu.waitForExistence(timeout: 4)
        case .afterGrid:
            settle(app, strip)
            let tabs = tabsButton(app)
            guard tabs.waitForExistence(timeout: 5) else { return false }
            tabs.tap()
            let done = app.buttons["tabs.overview.done"]
            guard done.waitForExistence(timeout: 8) else { return false }
            pause(1.0)
            return done.isHittable
        case .rest, .midScroll, .midSettle, .afterSwipe:
            settle(app, strip)
            return !menu.exists
        }
    }

    /// The touches of one moment, the tap on the + last.
    @MainActor
    private func makeStrokes(_ moment: Moment, delay: Double, plus: CGPoint, screen: CGRect, strip: CGRect,
                             app: XCUIApplication, n: Int, next: Bool = true) -> [Touches.Stroke] {
        switch moment {
        case .rest:
            return [Touches.tap(plus, at: 0)]
        case .afterClose:
            // A tap low on the page, outside the menu, closes it (UIKit's popover takes that touch).
            let outside = CGPoint(x: screen.midX, y: screen.minY + screen.height * 0.6)
            return [Touches.tap(outside, at: 0), Touches.tap(plus, at: Touches.tapLength + delay)]
        case .midScroll:
            // A flick up the page (down it on every other tap, so it never runs out of page).
            let x = screen.midX
            let (from, to) = n % 2 == 0 ? (0.68, 0.38) : (0.38, 0.68)
            let flick = Touches.Stroke(points: [
                (CGPoint(x: x, y: screen.minY + screen.height * from), 0),
                (CGPoint(x: x, y: screen.minY + screen.height * (from + to) / 2), 0.05),
                (CGPoint(x: x, y: screen.minY + screen.height * to), 0.1),
            ])
            return [flick, Touches.tap(plus, at: 0.1 + delay)]
        case .midSettle:
            // A short slow drag toward the previous tab, held still before it lifts: the row springs back
            // to the tab it was on.
            let start = CGPoint(x: strip.midX - 30, y: strip.midY)
            let drag = Touches.Stroke(points: [
                (start, 0),
                (CGPoint(x: start.x + 20, y: start.y), 0.12),
                (CGPoint(x: start.x + 40, y: start.y), 0.24),
                (CGPoint(x: start.x + 40, y: start.y), 0.34),
            ])
            return [drag, Touches.tap(plus, at: 0.34 + delay)]
        case .afterGrid:
            let done = app.buttons["tabs.overview.done"].frame
            let at = CGPoint(x: done.maxX - 24, y: done.midY)
            return [Touches.tap(at, at: 0), Touches.tap(plus, at: Touches.tapLength + delay)]
        case .afterSwipe:
            // A fling across the page's middle, past half its width (ContentPagingUITests' `fling`),
            // toward the next tab (leftward) or back.
            let y = screen.minY + screen.height * 0.42
            let (from, to) = next ? (0.82, 0.28) : (0.18, 0.72)
            let steps = 6
            let length = 0.12
            let fling = Touches.Stroke(points: (0...steps).map { i in
                let f = Double(i) / Double(steps)
                return (CGPoint(x: screen.minX + screen.width * (from + (to - from) * f), y: y), length * f)
            })
            return [fling, Touches.tap(plus, at: length + delay)]
        }
    }

    /// The menu closed and the row at rest on a tab.
    @MainActor
    private func settle(_ app: XCUIApplication, _ strip: XCUIElement) {
        let menu = newTabMenu(app)
        if menu.exists {
            let screen = app.windows.firstMatch.frame
            _ = Touches.play([Touches.tap(CGPoint(x: screen.midX, y: screen.minY + screen.height * 0.6), at: 0)])
        }
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline, menu.exists || !value(strip).contains("centered") || app.buttons["tabs.overview.done"].exists {
            pause(0.2)
        }
        pause(0.6)
    }

    // MARK: Helpers

    /// Where a person taps the +: its glyph, 25 pt into the New Tab chip (NewTabPeekUITests).
    @MainActor
    private func plusPoint(_ app: XCUIApplication, _ strip: XCUIElement) -> CGPoint? {
        let chip = app.descendants(matching: .any)["tabs.strip.new"]
        guard chip.waitForExistence(timeout: 5) else { return nil }
        let frame = chip.frame
        return CGPoint(x: min(frame.minX + 25, strip.frame.maxX - 8), y: strip.frame.midY)
    }

    @MainActor
    private func newTabMenu(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["tabs.newTabMenu"]
    }

    /// One tap's row, as it happens (a test that stops early keeps the rows before it).
    @MainActor
    private func note(_ kind: String, _ n: Int, _ row: String) {
        print("CMUX_PLUS \(kind) \(row) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let attachment = XCTAttachment(string: row)
        attachment.name = "plus-\(kind)-row-\(n)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The strip's accessibility value, or "absent" (the tab grid hides it).
    @MainActor
    private func value(_ strip: XCUIElement) -> String {
        guard strip.exists else { return "absent" }
        // `snapshot()` throws, where `value` fails the test, if it went in between.
        return ((try? strip.snapshot())?.value as? String) ?? "absent"
    }

    @MainActor
    private func tabsButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
    }

    @MainActor
    private func launchWorkspace(_ demo: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", demo,
                                "-cmuxMobile.settings.appearance", "light"] + Self.stripOn
        app.launch()
        return app
    }

    /// A long page of rows, like the report Aziz was reading.
    static let longPage: String = {
        let rows = (1...160).map { "<tr><td>Row \($0): a part of the list that was read</td><td>Fixed: row \($0) is kept</td></tr>" }
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head>\
        <body style="font:18px -apple-system;padding:0 16px"><table>\(rows.joined())</table></body></html>
        """
        let encoded = html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return "data:text/html;charset=utf-8,\(encoded)"
    }()

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("CMUX_PLUS_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// UI-test pacing between steps (XCTWaiter, no thread sleep).
    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}

/// Touches at exact points and offsets, sent through the device's event synthesizer, as
/// `XCUIElement.pinch(withScale:velocity:)` sends its own (XCTest's `XCSynthesizedEventRecord` and
/// `XCPointerEventPath`, reached by name: XCUIAutomation has no public call for it). XCTest's own taps
/// wait for the app to go idle first, so a tap never lands while the row or the page still moves.
private enum Touches {
    /// Each stroke as its own record, the next one sent when its offset comes (counted from the
    /// first record's start): one record of several strokes delivered a later tap only some of the
    /// time (a tap after one that closed a popover or the tab grid never reached the strip, 1.5 s
    /// later). Returns how long after the second-to-last stroke lifted the last one went down,
    /// or nil when a record failed.
    @MainActor
    static func playInTurn(_ strokes: [Stroke]) -> Double? {
        let start = CACurrentMediaTime()
        var lastLift = start
        var gap = 0.0
        for (i, stroke) in strokes.enumerated() {
            guard let first = stroke.points.first, let last = stroke.points.last else { return nil }
            let wait = start + first.1 - CACurrentMediaTime()
            if wait > 0.005 { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "offset")], timeout: wait) }
            let down = CACurrentMediaTime()
            if i > 0 { gap = down - lastLift }
            let shifted = Stroke(points: stroke.points.map { ($0.0, $0.1 - first.1) })
            guard play([shifted]) else { return nil }
            lastLift = down + (last.1 - first.1)
        }
        return gap
    }

    /// One finger: down at the first point, through the rest, up at the last point's offset.
    struct Stroke {
        var points: [(CGPoint, Double)]
    }

    /// How long a tap's finger stays down.
    static let tapLength = 0.06

    static func tap(_ point: CGPoint, at offset: Double) -> Stroke {
        Stroke(points: [(point, offset), (point, offset + tapLength)])
    }

    private typealias RecordInit = @convention(c) (Unmanaged<AnyObject>, Selector, NSString, Int) -> Unmanaged<AnyObject>?
    private typealias TouchInit = @convention(c) (Unmanaged<AnyObject>, Selector, CGPoint, Double) -> Unmanaged<AnyObject>?
    private typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
    private typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
    private typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    /// XCTest keeps the completion and calls it later on its own queue: `@escaping` and `@Sendable`.
    private typealias Synthesize = @convention(c) (AnyObject, Selector, AnyObject, @escaping @convention(block) @Sendable () -> Void) -> Unmanaged<AnyObject>?

    /// Sends `strokes` as one record and waits until XCTest has played it. Returns whether it did.
    @MainActor
    static func play(_ strokes: [Stroke]) -> Bool {
        let device = XCUIDevice.shared
        let synthesizerName = NSSelectorFromString("eventSynthesizer")
        guard let recordClass = NSClassFromString("XCSynthesizedEventRecord"),
              let pathClass = NSClassFromString("XCPointerEventPath"),
              device.responds(to: synthesizerName),
              let synthesizer = device.perform(synthesizerName)?.takeUnretainedValue(),
              let synthesizerClass = object_getClass(synthesizer),
              case let (recordInit, recordInitName)? = method(recordClass, "initWithName:interfaceOrientation:", as: RecordInit.self),
              case let (add, addName)? = method(recordClass, "addPointerEventPath:", as: Add.self),
              case let (touchInit, touchInitName)? = method(pathClass, "initForTouchAtPoint:offset:", as: TouchInit.self),
              case let (move, moveName)? = method(pathClass, "moveToPoint:atOffset:", as: Move.self),
              case let (lift, liftName)? = method(pathClass, "liftUpAtOffset:", as: Lift.self),
              case let (synthesize, synthesizeName)? = method(synthesizerClass, "synthesizeEvent:completion:", as: Synthesize.self),
              let record = make(recordClass, { recordInit($0, recordInitName, "new tab plus" as NSString, 1) })
        else { return false }

        var end = 0.0
        for stroke in strokes {
            guard let first = stroke.points.first, let last = stroke.points.last,
                  let path = make(pathClass, { touchInit($0, touchInitName, first.0, first.1) }) else { return false }
            for (point, offset) in stroke.points.dropFirst() {
                move(path, moveName, point, offset)
            }
            lift(path, liftName, last.1)
            add(record, addName, path)
            end = max(end, last.1)
        }
        let done = XCTestExpectation(description: "touches sent")
        _ = synthesize(synthesizer, synthesizeName, record) { done.fulfill() }
        return XCTWaiter.wait(for: [done], timeout: 10 + end) == .completed
    }

    private static func method<T>(_ cls: AnyClass, _ name: String, as _: T.Type) -> (T, Selector)? {
        let selector = NSSelectorFromString(name)
        guard class_respondsToSelector(cls, selector), let imp = class_getMethodImplementation(cls, selector) else { return nil }
        return (unsafeBitCast(imp, to: T.self), selector)
    }

    /// alloc, then the class's own init: the init takes the instance it is sent (one retain handed
    /// over) and returns one retained.
    private static func make(_ cls: AnyClass, _ initialize: (Unmanaged<AnyObject>) -> Unmanaged<AnyObject>?) -> AnyObject? {
        guard let instance = class_createInstance(cls, 0).map({ $0 as AnyObject }) else { return nil }
        return initialize(Unmanaged.passRetained(instance))?.takeRetainedValue()
    }
}
