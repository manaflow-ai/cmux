import XCTest

/// The paged strip of horizontal tabs (Settings › Horizontal tabs; Conductor's iPhone toolbar):
/// every state and motion of it, captured for frame-by-frame review against the Conductor
/// recording (screens and, with the fleet step's `video`, the whole run). It also checks what
/// it can measure: the active chip is centered on the screen, the strip lists every pane's tabs
/// in the Mac's order, a drag pages one chip and the tab follows (across a pane's end into the
/// next pane), a short drag springs back, and the Mac's live changes (a tab opened, closed,
/// moved; a 49 tab workspace) slide into place with the active chip held in the middle.
///
/// Mock data: `CMUX_MOBILE_MOCK_STRIP=1` lists `ws-strip`: a pane of six tabs (Well-being check,
/// Ho, Greeting Message, zsh, Swift docs, a long title), a pane of one (server) and a pane of
/// two (tests, git). The test plays the Mac with Darwin notifications (`MockStripMac`).
final class PagedTabStripUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testStripDark() throws { try run(appearance: "dark") }

    @MainActor
    func testStripLight() throws { try run(appearance: "light") }

    /// Settings › Horizontal tabs off: the address capsule, as before.
    /// Every pane in one row: across panes by swipe and by tap, and the Mac's live changes.
    @MainActor
    func testAllPanesLiveDark() throws { try runAllPanes(appearance: "dark") }

    @MainActor
    func testAllPanesLiveLight() throws { try runAllPanes(appearance: "light") }

    /// A tap on a chip opens its tab, with the quick slide off (Release's default) and as the
    /// dock (DEV's), whose hold takes the touch before a chip's Button can (INTERNAL, 2026-12-03:
    /// a tap on the next chip did nothing in the dock).
    @MainActor
    func testChipTapQuickSlideOff() throws { try runTaps(quickSlide: "off", appearance: "light") }

    @MainActor
    func testChipTapQuickSlideDock() throws { try runTaps(quickSlide: "dock", appearance: "dark") }

    @MainActor
    func testStripOffKeepsTheCapsule() throws { try runOff(appearance: "dark") }

    @MainActor
    func testStripOffLight() throws { try runOff(appearance: "light") }

    /// With the strip off the pages run under the bar too: the agent chat and a terminal.
    @MainActor
    private func runOff(appearance a: String) throws {
        let app = open(appearance: a, strip: false)
        XCTAssertFalse(app.descendants(matching: .any)["tabs.strip"].exists, "no strip with the setting off")
        XCTAssertTrue(app.buttons["Page Menu"].firstMatch.waitForExistence(timeout: 10) || app.buttons["Tabs"].exists)
        pause(1.0)
        shot(app, "\(a)-off-capsule")
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        if tabs.waitForExistence(timeout: 5) { tabs.tap() }
        pause(1.2)
        let zsh = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'zsh'")).firstMatch
        if zsh.waitForExistence(timeout: 5), zsh.isHittable { zsh.tap() }
        pause(1.2)
        shot(app, "\(a)-off-terminal")
        assertNoSeam(app, below: 140, "\(a) terminal, strip off")
    }

    @MainActor
    private func run(appearance a: String) throws {
        let app = open(appearance: a, strip: true)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.0)
        report(app, "\(a)-rest-first")
        shot(app, "\(a)-01-rest-first")
        assertNoSeam(app, below: strip.frame.maxY + 40, "\(a) agent chat, strip on")
        assertRun(app, first: "t-strip-wellbeing", "the strip starts at the first pane's first tab")
        XCTAssertEqual(rowCount(strip), 10, "nine tabs of three panes and New Tab: \(strip.value ?? "-")")
        assertCentered(app, "t-strip-wellbeing")

        // A slow drag, held half way: both pages show, side by side.
        let y = strip.frame.midY
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: y))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -35, dy: 0)),
                     withVelocity: 120, thenHoldForDuration: 0.6)
        report(app, "\(a)-after-short-drag")
        // Released at 35 pt (well under half a chip, slowly): it springs back.
        pause(0.8)
        shot(app, "\(a)-02-short-drag-springs-back")
        assertActive(app, "t-strip-wellbeing", "a short slow drag springs back")

        // A drag past the middle: the next tab.
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -150, dy: 0)),
                     withVelocity: 300, thenHoldForDuration: 0.3)
        pause(0.9)
        shot(app, "\(a)-03-paged-to-ho")
        assertActive(app, "t-strip-ho", "a drag past half a chip pages")
        assertCentered(app, "t-strip-ho")

        // A fling: one page, never more.
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)),
                     withVelocity: 2500, thenHoldForDuration: 0)
        pause(1.0)
        shot(app, "\(a)-04-fling-one-page")
        assertActive(app, "t-strip-greeting", "a fling pages exactly one chip")

        // A tap on a neighbor chip: the strip and the page slide to it.
        let zsh = chip(app, "t-strip-zsh")
        // Partly under the strip's trailing fade: tap its visible leading edge, as a person would.
        if zsh.waitForExistence(timeout: 5), let at = liveFrame(app, "t-strip-zsh") {
            // Where it is now (its own frame can trail the row on iOS 27.2), partly under the New Tab
            // chip held at the trailing edge: tap its part left of where New Tab's tap begins, as a
            // person would (`newTabMinX`).
            let x = min(at.minX + at.width * 0.2, newTabMinX(app).map { $0 - 4 } ?? .infinity)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: at.midY)).tap()
        }
        print("CMUX_STRIP_TAP zsh=\(zsh.frame) strip=\(strip.frame)")
        pause(1.0)
        print("CMUX_STRIP_TRACE \(strip.value as? String ?? "-")")
        report(app, "\(a)-after-tap")
        shot(app, "\(a)-05-tap-neighbor")
        assertNoSeam(app, below: strip.frame.maxY + 40, "\(a) terminal, strip on")
        assertActive(app, "t-strip-zsh", "a tapped chip becomes the tab")

        // Back toward the start: a drag right.
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 150, dy: 0)),
                     withVelocity: 300, thenHoldForDuration: 0.2)
        pause(1.0)
        print("CMUX_STRIP_TRACE_BACK \(strip.value as? String ?? "-")")
        shot(app, "\(a)-06-paged-back")
        assertActive(app, "t-strip-greeting", "a drag right pages back")

        // Out to the last tab (the long title, truncated) and the New Tab chip after it.
        for expected in ["t-strip-zsh", "t-strip-docs", "t-strip-long"] {
            center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)),
                         withVelocity: 2000, thenHoldForDuration: 0)
            pause(0.9)
            print("CMUX_STRIP_TRACE_FLING \(expected) \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
            assertActive(app, expected, "each fling pages one chip")
            if expected == "t-strip-docs" {
                // A web page: the chips stay on top and its search field sits at the bottom.
                XCTAssertTrue(app.descendants(matching: .any)["browser.bottomSearch"].waitForExistence(timeout: 5),
                              "a browser tab's search field is at the bottom")
                shot(app, "\(a)-07b-browser-bottom-search")
            }
        }
        shot(app, "\(a)-07-long-title")
        assertActive(app, "t-strip-long", "three flings reach the last tab")
        report(app, "\(a)-long")

        // The active chip opens the tab's menu, the drawer out of its chip (cmux#74924). It covers
        // the page, so it closes with its own close button: a tap at the middle of the screen
        // picked one of its rows (Command Palette…), and the grid never came.
        let active = chip(app, "t-strip-long")
        if active.isHittable { active.tap() }
        pause(1.0)
        shot(app, "\(a)-08-active-chip-menu")
        let close = app.buttons["tabs.tabDrawer.close"].firstMatch
        if close.waitForExistence(timeout: 3) { close.tap() }
        pause(0.8)

        // The grid: a tab of another pane opens in the same row of every pane's tabs.
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        if tabs.waitForExistence(timeout: 5) { tabs.tap() }
        pause(1.2)
        shot(app, "\(a)-09-grid")
        let server = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'server'")).firstMatch
        if server.waitForExistence(timeout: 5), server.isHittable { server.tap() }
        pause(1.2)
        shot(app, "\(a)-10-one-tab-pane")
        report(app, "\(a)-one-tab-pane")
        assertActive(app, "t-strip-solo", "the grid's tab of the second pane is the active chip")
        assertRun(app, containing: ["t-strip-long", "t-strip-solo", "t-strip-tests"], "a pane of one sits between its neighbors' tabs")
        assertCentered(app, "t-strip-solo")

        if tabs.waitForExistence(timeout: 5) { tabs.tap() }
        pause(1.2)
        let tests = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'tests'")).firstMatch
        if tests.waitForExistence(timeout: 5), tests.isHittable { tests.tap() }
        pause(1.2)
        shot(app, "\(a)-11-two-tab-pane")
        assertActive(app, "t-strip-tests", "the third pane's first tab")
        assertRun(app, containing: ["t-strip-solo", "t-strip-tests", "t-strip-git"], "the third pane after the second")

        // At a pane's first chip a drag right crosses back into the pane before it.
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 150, dy: 0)),
                     withVelocity: 300, thenHoldForDuration: 0.2)
        pause(0.9)
        shot(app, "\(a)-12-drag-back-across-panes")
        assertActive(app, "t-strip-solo", "a drag right from the third pane's first tab lands on the second pane's tab")
    }

    /// Taps, one per kind of chip: the next chip, the one after it, the active chip (its page
    /// menu, no tab change), a chip back, then from the second pane's tab the first pane's last chip.
    @MainActor
    private func runTaps(quickSlide q: String, appearance a: String) throws {
        let app = open(appearance: a, strip: true, quickSlide: q)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "\(q)-40-rest")
        assertActive(app, "t-strip-wellbeing", "\(q): starts on the first tab")
        assertCentered(app, "t-strip-wellbeing")
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))

        for (id, name) in [("t-strip-ho", "41-tapped-next"), ("t-strip-greeting", "42-tapped-next-again")] {
            tapChip(app, id)
            pause(1.0)
            print("CMUX_STRIP_TAPS \(q) \(id) \(strip.value as? String ?? "-") active=\(activeID(app) ?? "-")")
            shot(app, "\(q)-\(name)")
            assertActive(app, id, "\(q): a tapped chip becomes the tab")
            assertCentered(app, id)
        }

        // The active chip: the tab's menu ("menu tap", then "menu native" or "menu fallback"), and
        // the tab stays.
        center.tap()
        pause(1.0)
        print("CMUX_STRIP_TAPS \(q) active \(strip.value as? String ?? "-")")
        shot(app, "\(q)-43-tapped-active")
        XCTAssertTrue((strip.value as? String ?? "").hasPrefix("menu"), "\(q): the active chip took the tap: \(strip.value ?? "-")")
        assertActive(app, "t-strip-greeting", "\(q): a tap on the active chip keeps the tab")
        // Away: a tap outside the menu closes it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
        pause(0.8)

        // Back one: the chip left of the middle.
        tapChip(app, "t-strip-ho")
        pause(1.0)
        shot(app, "\(q)-44-tapped-back")
        assertActive(app, "t-strip-ho", "\(q): a tapped chip to the left becomes the tab")

        // Into the second pane, then a tap on the first pane's last chip, past the divider. (From
        // the first pane's long last chip, the second pane's chip sits under the grid button.)
        for _ in 0..<5 {
            fling(center)
            pause(0.8)
        }
        assertActive(app, "t-strip-solo", "\(q): five flings reach the second pane's tab")
        tapChip(app, "t-strip-long")
        pause(1.0)
        shot(app, "\(q)-45-tapped-across-panes")
        assertActive(app, "t-strip-long", "\(q): a tapped chip of the pane before becomes the tab")
        assertCentered(app, "t-strip-long")
    }

    /// Every pane's tabs in one row (Aziz, 2026-12-03): a swipe off a pane's last tab lands on the
    /// next pane's first, a tapped chip of another pane opens that tab, and the Mac's changes
    /// (`MockStripMac`) slide in with the active chip held centered. Then a 49 tab workspace pages
    /// as smoothly as a short one.
    @MainActor
    private func runAllPanes(appearance a: String) throws {
        let app = open(appearance: a, strip: true)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "\(a)-20-all-panes-rest")
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        for expected in ["t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long"] {
            fling(center)
            pause(0.8)
            assertActive(app, expected, "each fling pages one chip")
        }
        report(app, "\(a)-end-of-pane-1")
        shot(app, "\(a)-21-end-of-first-pane-divider-ahead")

        // Off the first pane's last tab: the second pane's tab.
        fling(center)
        pause(0.9)
        shot(app, "\(a)-22-swiped-into-second-pane")
        assertActive(app, "t-strip-solo", "a swipe off a pane's last tab lands on the next pane's first")
        assertCentered(app, "t-strip-solo")

        // A tap on the third pane's chip: that tab, in that pane.
        tapChip(app, "t-strip-tests")
        pause(1.0)
        shot(app, "\(a)-23-tapped-third-pane")
        assertActive(app, "t-strip-tests", "a tapped chip of another pane opens that tab")
        assertCentered(app, "t-strip-tests")

        // The Mac opens a tab in the second pane (before the active chip): it grows in, and the
        // active chip stays in the middle.
        live(app, "add", a, "24-mac-opened-tab-before-active")
        XCTAssertTrue(chip(app, "t-strip-live-1").waitForExistence(timeout: 3), "the Mac's new tab has a chip")
        assertActive(app, "t-strip-tests", "the active tab stays active")
        assertCentered(app, "t-strip-tests")
        assertRun(app, containing: ["t-strip-solo", "t-strip-live-1", "t-strip-tests"], "the new tab is the second pane's last")

        // The Mac opens one in the first pane, far to the left.
        live(app, "add-first", a, "25-mac-opened-tab-in-first-pane")
        assertCentered(app, "t-strip-tests")
        XCTAssertEqual(rowCount(strip), 12, "two more tabs: \(strip.value ?? "-")")

        // The Mac reorders the third pane: the active chip moves one place and the row follows it.
        live(app, "move", a, "26-mac-moved-tabs")
        assertActive(app, "t-strip-tests", "the moved tab stays active")
        assertCentered(app, "t-strip-tests")
        assertRun(app, containing: ["t-strip-live-1", "t-strip-git", "t-strip-tests"], "the third pane reversed")

        // The Mac closes both: they fade and the row closes up.
        live(app, "close", a, "27-mac-closed-first-pane-tab")
        live(app, "close", a, "28-mac-closed-second-pane-tab")
        XCTAssertFalse(chip(app, "t-strip-live-1").exists, "the closed tab's chip is gone")
        assertCentered(app, "t-strip-tests")
        XCTAssertEqual(rowCount(strip), 10, "back to nine tabs: \(strip.value ?? "-")")

        // Eight more panes of five tabs: a 49 tab row. Only the chips near the screen are views.
        live(app, "many", a, "29-mac-laid-out-49-tabs")
        XCTAssertEqual(rowCount(strip), 50, "49 tabs and New Tab: \(strip.value ?? "-")")
        let drawn = chipIDs(app).count
        print("CMUX_STRIP_MANY drawn=\(drawn)")
        XCTAssertLessThanOrEqual(drawn, 20, "a 49 tab row draws the chips near the screen only (\(drawn))")
        // Twelve flings across five panes, one page each, each landing centered.
        // The third pane ends with the active tab (tests); the new panes (4 to 11) come after it.
        let expected = Array((4...6).flatMap { pane in (1...5).map { "t-strip-p\(pane)-\($0)" } }.prefix(12))
        let started = Date()
        for id in expected {
            fling(center)
            pause(0.55)
            assertActive(app, id, "a fling on a 49 tab row pages one chip")
        }
        print("CMUX_STRIP_MANY flings=\(expected.count) seconds=\(String(format: "%.2f", Date().timeIntervalSince(started)))")
        pause(0.6)
        shot(app, "\(a)-30-paged-across-many-panes")
        assertCentered(app, expected.last ?? "")
        report(app, "\(a)-many")
    }

    /// The mock Mac's change `action`, with shots while it slides in (about 0.1 s and 0.25 s
    /// after) and once it settled.
    @MainActor
    private func live(_ app: XCUIApplication, _ action: String, _ a: String, _ name: String) {
        print("CMUX_STRIP_LIVE \(action) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("com.cmux.mock.strip.\(action)" as CFString), nil, nil, true)
        pause(0.1)
        shot(app, "\(a)-\(name)-a-moving")
        pause(0.15)
        shot(app, "\(a)-\(name)-b-moving")
        pause(0.9)
        shot(app, "\(a)-\(name)")
        report(app, "\(a)-\(name)")
    }

    /// A quick flick left: one page on.
    @discardableResult
    private func fling(_ center: XCUICoordinate) -> Date {
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)),
                     withVelocity: 2000, thenHoldForDuration: 0)
        return Date()
    }

    /// Taps chip `id` where it shows, its visible part (it may sit partly under the strip's fade).
    @MainActor
    private func tapChip(_ app: XCUIApplication, _ id: String) {
        let element = chip(app, id)
        guard element.waitForExistence(timeout: 3) else { return XCTFail("chip \(id) missing") }
        let f = liveFrame(app, id) ?? element.frame
        var x = f.midX > app.frame.midX ? f.minX + min(24, f.width * 0.3) : f.maxX - min(24, f.width * 0.3)
        // Right of the middle a chip shows left of the New Tab chip, held at the strip's trailing
        // edge (`PagedTabStrip.newTabPeek`), and up to 12 pt into it: from there on, a tap is New
        // Tab's (`newTabMinX`).
        if f.midX > app.frame.midX, let held = newTabMinX(app) { x = min(x, held - 4) }
        print("CMUX_STRIP_TAPCHIP \(id) live=\(f) own=\(element.frame)")
        // Kept in the evidence (the runner's stdout is not): where each tap went, and why.
        let note = XCTAttachment(string: "tap \(id) at x \(Int(x)) y \(Int(f.midY)); live \(f); own \(element.frame); "
                                 + "strip \(app.descendants(matching: .any)["tabs.strip"].value as? String ?? "-")")
        note.name = "tap-\(id)"
        note.lifetime = .keepAlways
        add(note)
        // A chip under the bar's own buttons is not one a person can tap.
        for label in ["Back", "Tabs"] {
            let button = app.buttons.matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch
            if button.exists, button.frame.insetBy(dx: -4, dy: 0).contains(CGPoint(x: x, y: f.midY)) {
                return XCTFail("chip \(id) at x \(Int(x)) is under the \(label) button \(button.frame)")
            }
        }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: f.midY)).tap()
    }

    /// Where the New Tab chip's tap begins on screen, when it is held at the strip's trailing edge:
    /// its button's frame, which starts `newTabCut` (12 pt) into the chip, just before its "+".
    /// Left of that the chip sliding under it still shows, and a tap there is that chip's.
    @MainActor
    private func newTabMinX(_ app: XCUIApplication) -> CGFloat? {
        let newTab = app.descendants(matching: .any)["tabs.strip.new"]
        return newTab.exists ? newTab.frame.minX : nil
    }

    /// The whole row in the Mac's order: every pane's tabs, pane by pane.
    private static let allPanes = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs",
                                   "t-strip-long", "t-strip-solo", "t-strip-tests", "t-strip-git"]

    /// The chips drawn now are a run of the row in order (the row draws the chips near the
    /// screen only), starting at `first`.
    @MainActor
    private func assertRun(_ app: XCUIApplication, first: String, _ message: String) {
        let ids = chipIDs(app)
        XCTAssertEqual(ids.first, first, "\(message): \(ids)")
        XCTAssertTrue(isRun(ids, of: Self.allPanes), "\(message): \(ids) is a run of \(Self.allPanes)")
    }

    /// `ids`, in this order with nothing between, are among the chips drawn now.
    @MainActor
    private func assertRun(_ app: XCUIApplication, containing ids: [String], _ message: String) {
        let drawn = chipIDs(app)
        XCTAssertTrue(isRun(ids, of: drawn), "\(message): \(ids) in \(drawn)")
    }

    private func isRun(_ ids: [String], of row: [String]) -> Bool {
        guard !ids.isEmpty, ids.count <= row.count else { return false }
        return (0...(row.count - ids.count)).contains { Array(row[$0..<($0 + ids.count)]) == ids }
    }

    // MARK: Helpers

    @MainActor
    private func open(appearance: String, strip: Bool, quickSlide: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", strip ? "<true/>" : "<false/>"]
        if let quickSlide { app.launchArguments += ["-devswitch.tabs.quickSlide", quickSlide] }
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    @MainActor
    private func chipIDs(_ app: XCUIApplication) -> [String] {
        chips(app, "tabs.strip.chip.").map { $0.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") }
    }

    /// Chip `id`, whatever its element type: the active chip carries its tab's menu, and iOS 27.2
    /// can type it a pop-up button where a query for buttons fails its snapshot.
    @MainActor
    private func chip(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "tabs.strip.chip.\(id)").firstMatch
    }

    /// The strip's chips drawn now whose identifiers start with `prefix`, in the row's order, read
    /// from one snapshot of the strip: elements bound by index resolve again on every property read,
    /// and a chip drawn in or out between two reads failed the test ("Failed to get matching
    /// snapshot", iOS 27.2).
    @MainActor
    private func chips(_ app: XCUIApplication, _ prefix: String) -> [XCUIElementSnapshot] {
        guard let root = try? app.descendants(matching: .any)["tabs.strip"].snapshot() else { return [] }
        var found: [XCUIElementSnapshot] = []
        func walk(_ node: XCUIElementSnapshot) {
            if node.identifier.hasPrefix(prefix) { found.append(node) }
            node.children.forEach(walk)
        }
        walk(root)
        return found
    }

    /// How many chips the row has (New Tab included), from the strip's value ("... centered 3 of
    /// 10; quick dock: idle"): its chips near the screen are the only views.
    private func rowCount(_ strip: XCUIElement) -> Int? {
        let value = strip.value as? String ?? ""
        guard let range = value.range(of: #" of (\d+)"#, options: .regularExpression) else { return nil }
        return Int(value[range].dropFirst(4))
    }

    @MainActor
    private func activeID(_ app: XCUIApplication) -> String? {
        chips(app, "tabs.strip.chip.").first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    @MainActor
    private func assertActive(_ app: XCUIApplication, _ id: String, _ message: String) {
        XCTAssertEqual(activeID(app), id, message)
    }

    /// The active chip is in the middle of the screen: by the strip's own report that it rests
    /// centered on that chip, and at the first rest by its frame too (within a point). iOS 27.2 can
    /// leave the chips' accessibility frames where the row rested before (`liveFrame`).
    @MainActor
    private func assertCentered(_ app: XCUIApplication, _ id: String) {
        let element = chip(app, id)
        guard element.exists else { return XCTFail("chip \(id) missing") }
        XCTAssertTrue(element.isSelected, "\(id) is the active chip")
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let deadline = Date().addingTimeInterval(2)
        while !(strip.value as? String ?? "").contains("centered"), Date() < deadline { pause(0.2) }
        let value = strip.value as? String ?? "-"
        XCTAssertTrue(value.contains("centered"), "\(id) centered: \(value)")
        if !checkedFirstRest {
            checkedFirstRest = true
            XCTAssertEqual(element.frame.midX, app.frame.midX, accuracy: 1, "\(id) centered: \(element.frame)")
        }
    }

    private var checkedFirstRest = false

    /// A snapshot's chips agree with each other: each chip's value says where it sits from the
    /// current tab ("Current tab", "2 to the right"), the values are all different, and the chips'
    /// frames run in that order, a gap apart. iOS 27.2 refreshes a chip's frame with its
    /// attributes, one chip at a time after a page turn, so a snapshot between two refreshes can
    /// hold one chip's new frame beside another's old one (r10, 2026-12-04: a tap on the next
    /// chip but one hit the chip after it).
    @MainActor
    private func agree(_ chips: [XCUIElementSnapshot]) -> Bool {
        func step(_ s: XCUIElementSnapshot) -> Int? {
            guard let v = s.value as? String else { return nil }
            if v == "Current tab" { return 0 }
            let parts = v.split(separator: " ")
            guard parts.count == 4, let n = Int(parts[0]) else { return nil }
            return parts[3] == "left" ? -n : n
        }
        let steps = chips.map(step)
        guard !chips.isEmpty, steps.allSatisfy({ $0 != nil }) else { return false }
        let known = steps.compactMap { $0 }
        guard Set(known).count == known.count, known.contains(0) else { return false }
        // In step order, each chip starts after the one before ends, a gap (or a pane's wider gap)
        // apart: a chip still at its old frame overlaps its neighbor or leaves a chip-wide hole.
        let ordered = zip(chips, known).sorted { $0.1 < $1.1 }.map { $0.0.frame }
        return zip(ordered, ordered.dropFirst()).allSatisfy { a, b in (-1...40).contains(b.minX - a.maxX) }
    }

    /// Where chip `id` is on screen now, the row resting with its active chip in the middle. iOS
    /// 27.2 can leave the chips' accessibility frames where the row rested before, all of them by
    /// the same amount: a chip is as far from the middle as its frame is from the active chip's.
    @MainActor
    private func liveFrame(_ app: XCUIApplication, _ id: String) -> CGRect? {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let deadline = Date().addingTimeInterval(2)
        while !(strip.value as? String ?? "").contains("centered"), Date() < deadline { pause(0.2) }
        guard (strip.value as? String ?? "").contains("centered") else { return nil }
        var snap = chips(app, "tabs.strip.chip.")
        while !agree(snap), Date() < deadline.addingTimeInterval(2) {
            pause(0.2)
            snap = chips(app, "tabs.strip.chip.")
        }
        var frame: CGRect?, active: CGRect?
        for c in snap {
            if c.identifier == "tabs.strip.chip.\(id)" { frame = c.frame }
            if c.isSelected { active = c.frame }
        }
        guard let frame, let active else { return nil }
        return frame.offsetBy(dx: app.frame.midX - active.midX, dy: 0)
    }

    /// Every chip's frame, for the report's measurements.
    @MainActor
    private func report(_ app: XCUIApplication, _ label: String) {
        let frames = chips(app, "tabs.strip.").map { "\($0.identifier)=\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width))x\(Int($0.frame.height))\($0.isSelected ? "*" : "")" }
        let back = app.buttons["Back"].firstMatch
        print("CMUX_STRIP \(label) screen=\(Int(app.frame.width)) back=\(back.exists ? "\(back.frame)" : "none") \(frames.joined(separator: " "))")
    }

    /// The page's background runs up under the bar to the top of the screen: the color at the
    /// very top (beside the status bar's clock and icons) is the page's own color below the bar.
    /// The top is read at both screen edges, outside the page's text margins: a chat's text runs up
    /// under the bar, blurred, so the middle of the top reads that text (iOS 27.2, 2026-12-04).
    /// Even at the edges that blur lifts a black chat page a little where the text is long: 13 at
    /// x 3 and 11 at x 399 over 0 (iPhone 17 Pro, 2026-12-05). A seam, the bar's own color, is far
    /// more: a dark system background is 28 or more over black.
    static let seamTolerance = 16

    private func assertNoSeam(_ app: XCUIApplication, below y: CGFloat, _ label: String) {
        let image = app.screenshot().image
        let page = pixel(image, at: CGPoint(x: app.frame.maxX - 3, y: y))
        for x in [app.frame.minX + 3, app.frame.maxX - 3] {
            let top = pixel(image, at: CGPoint(x: x, y: 2))
            print("CMUX_STRIP_SEAM \(label) x=\(Int(x)) top=\(top) page=\(page) y=\(Int(y))")
            guard let top, let page else { return XCTFail("\(label): no pixels") }
            let delta = zip(top, page).map { abs(Int($0) - Int($1)) }.max() ?? 0
            XCTAssertLessThanOrEqual(delta, Self.seamTolerance, "\(label): the top of the screen at x \(Int(x)) \(top) is not the page's color \(page)")
        }
    }

    /// One pixel's RGB at a point of `image` (points, top-left origin).
    private func pixel(_ image: UIImage, at p: CGPoint) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }
        let x = Int(p.x * image.scale), y = Int(p.y * image.scale)
        guard x >= 0, y >= 0, x < cg.width, y < cg.height else { return nil }
        var data = [UInt8](repeating: 0, count: 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // The pixel at (x, y) from the top lands on the 1x1 context.
            ctx.draw(cg, in: CGRect(x: -x, y: y - cg.height + 1, width: cg.width, height: cg.height))
            return true
        }
        return drawn ? Array(data[0..<3]) : nil
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        // Wall clock of the shot, to find it in the step's screen recording (ui-video-start.txt).
        print("CMUX_STRIP_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "strip-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
