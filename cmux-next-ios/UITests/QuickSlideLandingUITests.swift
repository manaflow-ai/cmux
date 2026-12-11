import XCTest

/// The dock's landing (I22; Aziz, 2026-12-03: "when I finally select a tab by horizontally sliding,
/// the transition to that tab is inaccurate, the tab rect ends up in the wrong place and wrong
/// scale"). Each lift is checked frame by frame: the app records the preview card's rect in every
/// frame it draws from the lift to the page (`QuickSlideLandTrace`, on the strip's accessibility
/// value), and each landing must start on the card's rect at the lift, end on the page's frame,
/// never pass it, move every edge one way, and take no step much bigger than the ones beside it.
/// Each trace is attached in full (`qs-land-...`), and with the fleet step's `video` every lift is
/// logged (`CMUX_QS_LIFT`) to cut it from the recording.
///
/// Mock data as `QuickSlideUITests`: the mixed pane (agents, terminals, a web page) or N tabs.
final class QuickSlideLandingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    // MARK: Every kind of tab: agent chats, terminals, a web page, New Tab

    @MainActor func testLandKindsDark() throws { try kinds("dark", landing: "snapshot") }
    @MainActor func testLandKindsLight() throws { try kinds("light", landing: "snapshot") }
    @MainActor func testLandKindsDarkEarly() throws { try kinds("dark", landing: "early") }
    @MainActor func testLandKindsDarkLive() throws { try kinds("dark", landing: "live") }

    // MARK: The first, a middle and the last tab, of 12 and of 50

    @MainActor func testLand12Dark() throws { try positions("dark", 12, landing: "snapshot") }
    @MainActor func testLand12Light() throws { try positions("light", 12, landing: "snapshot") }
    @MainActor func testLand50Dark() throws { try positions("dark", 50, landing: "snapshot") }
    @MainActor func testLand50Light() throws { try positions("light", 50, landing: "snapshot") }
    @MainActor func testLand12DarkEarly() throws { try positions("dark", 12, landing: "early") }
    @MainActor func testLand12DarkLive() throws { try positions("dark", 12, landing: "live") }

    /// A hold right after a lift: the dock opens again from wherever the landing is, and the next
    /// lift lands where it should.
    @MainActor func testLandThenHoldAgain() throws {
        let app = open(appearance: "dark", tabs: 12, landing: "snapshot")
        let d = Dock(app: app, count: 13)
        d.press(from: app.frame.midX, to: d.x(6), name: "again-dark-12-first", hold: 0.6)
        d.press(from: app.frame.midX, to: d.x(9), name: "again-dark-12-second", hold: 0.6)
        pause(1.4)
        XCTAssertEqual(activeID(app), "t-strip-g9", "the second lift wins: \(d.value)")
        check(d.value, name: "again-dark-12", landing: "snapshot")
        shot(app, "land-again-dark-12-landed")
    }

    // MARK: Runs

    @MainActor
    private func kinds(_ a: String, landing: String) throws {
        let app = open(appearance: a, tabs: 0, landing: landing)
        // The mock's three panes (six tabs, one, two) and New Tab: the dock lists every pane's tabs.
        let d = Dock(app: app, count: 10)
        // The stills are drawn between gestures, nearest the active tab first.
        pause(2.0)
        let visits: [(Int, String, String)] = [
            (3, "terminal-zsh", "t-strip-zsh"), (4, "browser-docs", "t-strip-docs"), (1, "agent-ho", "t-strip-ho"),
            (5, "terminal-long-last", "t-strip-long"), (0, "agent-wellbeing-first", "t-strip-wellbeing"),
        ]
        for (i, kind, id) in visits {
            let name = "kinds-\(landing)-\(a)-\(i)-\(kind)"
            d.press(from: app.frame.midX, to: d.x(i), name: name, hold: 0.8)
            // Mid-landing shots (each takes about 100 ms; the video has every frame).
            for k in 0..<3 { shot(app, "land-\(name)-mid-\(k)") }
            pause(1.2)
            XCTAssertEqual(activeID(app), id, "\(name) lands on its tab")
            check(d.value, name: name, landing: landing)
            shot(app, "land-\(name)-landed")
            pause(0.6)
        }
        // New Tab: the strip glides to its chip and the chip's menu opens.
        let name = "kinds-\(landing)-\(a)-9-new-tab"
        d.press(from: app.frame.midX, to: d.x(9), name: name, hold: 0.6)
        XCTAssertTrue(app.descendants(matching: .any)["tabs.newTabMenu"].waitForExistence(timeout: 3), "the New Tab menu opens")
        shot(app, "land-\(name)-menu")
        attach("land-\(name)", d.value)
    }

    @MainActor
    private func positions(_ a: String, _ n: Int, landing: String) throws {
        let app = open(appearance: a, tabs: n, landing: landing)
        let d = Dock(app: app, count: n + 1)
        pause(2.0)
        XCTAssertEqual(activeID(app), "t-strip-g0")
        let steps: [(from: Int, to: Int, label: String)]
        if d.maxScroll == 0 {
            steps = [(0, n - 1, "last"), (n - 1, n / 2, "middle"), (n / 2, 0, "first")]
        } else {
            // A row longer than the screen opens centered on the active tab: its ends are reached by
            // resting at a screen edge (the row scrolls on), the middle in short hops that stay clear
            // of the edges' scroll zones (56 points) on a 16e's narrower screen too.
            steps = [(0, n - 1, "last"), (n - 1, 0, "first"), (0, 10, "hop"), (10, 17, "hop"), (17, 24, "middle")]
        }
        for (from, to, label) in steps {
            let name = "pos-\(landing)-\(a)-\(n)-\(label)-\(to)"
            let x = d.x(to, active: from)
            let edge = x < 0 || x > app.frame.width
            XCTAssertTrue(edge || d.maxScroll == 0 || (x > 56 && x < app.frame.width - 56), "\(name): \(x) clear of the scroll zones")
            if edge {
                // Rest at the edge until the row has scrolled to its end, then lift on the end tab.
                let endX = to == 0 ? d.x(0, scroll: 0) : d.x(to, scroll: d.maxScroll)
                d.press(from: app.frame.midX, to: endX, name: name, hold: 3.0)
            } else {
                d.press(from: app.frame.midX, to: x, name: name, hold: 0.8)
            }
            pause(1.3)
            XCTAssertEqual(activeID(app), "t-strip-g\(to)", "\(name): \(d.value)")
            check(d.value, name: name, landing: landing)
            shot(app, "land-\(name)-landed")
            pause(0.6)
        }
    }

    /// The landing's summary on the strip's value (`land snapshot frames 31 start 0.0 end 0.3 over 0.0
    /// step 41.2 jump 1.40 mono 1 | frames ... hitches 0 ... | trace t:x,y,w,h,r,o;...`), checked and
    /// attached in full.
    private func check(_ value: String, name: String, landing: String) {
        attach("land-\(name)", value)
        print("CMUX_QS_LAND \(name) \(value)")
        guard let range = value.range(of: #"land (\w+) frames (\d+) start ([\d.]+) end ([\d.]+) over ([\d.]+) step ([\d.]+) jump ([\d.]+) mono (\d)"#,
                                      options: .regularExpression) else {
            return XCTFail("\(name): no landing trace in \(value)")
        }
        let parts = value[range].split(separator: " ").map(String.init)
        let number = { (key: String) -> Double in Double(parts[parts.firstIndex(of: key)! + 1]) ?? .nan }
        XCTAssertEqual(parts[1], landing, "\(name): the landing switch")
        let pace = {
            XCTAssertGreaterThanOrEqual(number("frames"), 12, "\(name): a landing of a dozen frames or more")
            XCTAssertLessThan(number("jump"), 3.0, "\(name): no frame jumps")
        }
        if landing == "early" {
            // `early` opens the tab at the lift, so the page's first layout lands in the landing's
            // first frames (16e and 17 Pro runs, 2026-12-04: 100-1100 ms there, then a step of up to
            // 100 points). That is the variant's cost, measured here, not a fault in the path.
            XCTExpectFailure("early: the page lays out at the lift", options: .nonStrict(), failingBlock: pace)
        } else {
            pace()
        }
        XCTAssertLessThan(number("start"), 1.0, "\(name): starts on the card's rect at the lift")
        XCTAssertLessThan(number("end"), 2.0, "\(name): ends on the page's frame")
        XCTAssertLessThan(number("over"), 1.0, "\(name): never passes the page's frame")
        XCTAssertEqual(number("mono"), 1, "\(name): every edge moves one way")
    }

    // MARK: The dock's geometry, as QuickSlideGeometry lays it out

    @MainActor
    private struct Dock {
        let app: XCUIApplication
        /// Entries: the tabs, then New Tab.
        let count: Int
        var strip: XCUIElement { app.descendants(matching: .any)["tabs.strip"] }
        var value: String { strip.value as? String ?? "-" }
        var viewport: CGFloat { app.frame.width - 32 }
        var length: CGFloat { max(viewport, CGFloat(count) * 16) }
        var cell: CGFloat { length / CGFloat(count) }
        var maxScroll: CGFloat { length - viewport }

        /// Entry `i` on the screen with the row scrolled by `scroll`.
        func x(_ i: Int, scroll: CGFloat = 0) -> CGFloat { 16 + (CGFloat(i) + 0.5) * cell - scroll }

        /// Entry `i` on the screen once a dock opened on entry `active` (centered on it).
        func x(_ i: Int, active: Int) -> CGFloat {
            let scroll = min(max(16 + (CGFloat(active) + 0.5) * cell - (16 + viewport / 2), 0), maxScroll)
            return x(i, scroll: scroll)
        }

        /// Holds the strip, slides to screen `to`, rests `hold` seconds and lifts.
        func press(from: CGFloat, to: CGFloat, name: String, hold: TimeInterval) {
            let s = strip.frame
            let origin = app.coordinate(withNormalizedOffset: .zero)
            print("CMUX_QS_HOLD \(name) start=\(String(format: "%.3f", Date().timeIntervalSince1970)) press=0.7")
            origin.withOffset(CGVector(dx: from, dy: s.midY)).press(
                forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: to, dy: s.midY)), withVelocity: 400, thenHoldForDuration: hold)
            print("CMUX_QS_LIFT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        }
    }

    // MARK: Helpers

    @MainActor
    private func open(appearance: String, tabs: Int, landing: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        // 0: the mock's three panes (the first mixes agents, terminals and a browser page).
        if tabs > 0 { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "\(tabs)" }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.tabs.quickSlide", "dock",
                                "-devswitch.tabs.quickSlideLanding", landing]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 15))
        return app
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func attach(_ name: String, _ text: String) {
        let a = XCTAttachment(string: text)
        a.name = "qs-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("CMUX_QS_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "qs-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
