import XCTest

/// Pane stacks next to pane stacks (Aziz, 2026-12-02: "all 4 adjacent tab panes 2+ tab panes"):
/// workspaces whose panes all hold two or more tabs, so every card in the grid is a stack and
/// the stacks' glass encasements and count badges sit side by side in rows and columns
/// (`-cmux-mobile-demo pane-stacks-adj-N`, DemoDriver). Each state is a screenshot; run with
/// `video` for the morphs. The glass itself is not in the accessibility tree, so its clearance is
/// measured in CmuxTabsKit's `StackClearanceTests`; this suite checks the badges' real frames
/// (no badge touches another badge or any close button) and records every state:
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=PaneStackEdgesUITests --arg video --artifact artifacts/ios-sim/evidence.zip
///
/// Add `--arg device=iPhone-SE-3rd-generation` (smallest), `--arg device=iPhone,17,Pro,Max`
/// (largest) or `--arg reducemotion=1` for the other sizes and Reduce Motion.
final class PaneStackEdgesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testA_Two_Light() { runAdjacent(2, dark: false) }
    @MainActor func testA_Two_Dark() { runAdjacent(2, dark: true) }
    @MainActor func testB_Three_Light() { runAdjacent(3, dark: false) }
    @MainActor func testB_Three_Dark() { runAdjacent(3, dark: true) }
    @MainActor func testC_Four_Light() { runAdjacent(4, dark: false) }
    @MainActor func testC_Four_Dark() { runAdjacent(4, dark: true) }
    @MainActor func testD_Six_Light() { runAdjacent(6, dark: false) }
    @MainActor func testD_Six_Dark() { runAdjacent(6, dark: true) }
    @MainActor func testE_Eight_Light() { runAdjacent(8, dark: false) }
    @MainActor func testE_Eight_Dark() { runAdjacent(8, dark: true) }

    /// Panes of 2, 9, 2, 120 and 3 tabs side by side: the 120 reads "99+" and its badge stays clear of
    /// the close button.
    @MainActor func testF_Mixed_Light() { runMixed(dark: false) }
    @MainActor func testF_Mixed_Dark() { runMixed(dark: true) }

    /// Four stacks in landscape (the grid keeps its columns; the cards grow).
    @MainActor func testG_Landscape_Light() { runAdjacent(4, dark: false, prefix: "land", landscape: true) }
    @MainActor func testG_Landscape_Dark() { runAdjacent(4, dark: true, prefix: "land", landscape: true) }

    /// The largest accessibility text size: the grid's titles and badges keep their sizes.
    @MainActor func testH_DynamicTypeXXXL() {
        runAdjacent(4, dark: false, prefix: "axxxl",
                    extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    /// From a page inside the second of four stacks to the grid: the zoom lands on that stack's
    /// front card while its neighbours' glass fades in around it.
    @MainActor func testI_ZoomToGrid_Light() { runZoom(dark: false) }
    @MainActor func testI_ZoomToGrid_Dark() { runZoom(dark: true) }

    // MARK: Runs

    @MainActor
    private func runAdjacent(_ n: Int, dark: Bool, prefix: String? = nil, landscape: Bool = false, extra: [String] = []) {
        let p = "\(prefix ?? "adj\(n)")-\(dark ? "dark" : "light")"
        let app = launch("pane-stacks-adj-\(n)", dark: dark, extra: extra)
        defer { app.terminate() }
        if landscape { XCUIDevice.shared.orientation = .landscapeLeft }
        let total = [2, 3, 2, 4].cycled(n).reduce(0, +)
        XCTAssertTrue(app.staticTexts["\(total) Tabs"].firstMatch.waitForExistence(timeout: 60), "the \(total)-tab grid\n\(app.debugDescription)")
        pause(2.0)
        attach("\(p)-0-folded")
        assertBadgesClear(app, "\(p) folded")
        XCTAssertGreaterThanOrEqual(badges(app).count, min(n, 2), "a badge on every stack on screen")
        // The workspace header stays in its band above the first row, at any text size.
        let title = app.staticTexts["workspace.grid.title"]
        if title.exists, let top = badges(app).first {
            XCTAssertLessThanOrEqual(title.frame.maxY, top.frame.minY, "\(p): the header \(title.frame) covers the first row's badge \(top.frame)")
        }

        // The second stack (the right column's on a phone): opening it wraps onto the next row,
        // between its folded neighbours.
        guard badges(app).count > 1 else { return }
        badges(app)[1].tap()
        burst("\(p)-1-opening")
        pause(1.2)
        attach("\(p)-2-open-second")
        assertBadgesClear(app, "\(p) second open")
        XCTAssertEqual(badges(app)[1].value as? String, "Open")
        badges(app)[1].tap()
        burst("\(p)-3-folding")
        pause(1.2)
        attach("\(p)-4-folded-again")
        assertBadgesClear(app, "\(p) folded again")

        // The first open, then the second as well: two open stacks next to folded ones.
        badges(app)[0].tap()
        burst("\(p)-5-opening-first")
        pause(1.2)
        attach("\(p)-6-open-first")
        assertBadgesClear(app, "\(p) first open")
        if let second = badges(app).first(where: { ($0.value as? String) == "Folded" }) {
            second.tap()
            pause(1.4)
            attach("\(p)-7-two-open")
            assertBadgesClear(app, "\(p) two open")
        }
    }

    @MainActor
    private func runMixed(dark: Bool) {
        let p = "mixed-\(dark ? "dark" : "light")"
        let app = launch("pane-stacks-mixed", dark: dark)
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["148 Tabs"].firstMatch.waitForExistence(timeout: 60), "the 148-tab grid\n\(app.debugDescription)")
        pause(2.0)
        attach("\(p)-0-folded")
        assertBadgesClear(app, "\(p) folded")
        let big = app.buttons.matching(NSPredicate(format: "label == 'Show 120 tabs in Pane 4'")).firstMatch
        XCTAssertTrue(big.waitForExistence(timeout: 5), "the 120-tab pane's badge\n\(app.debugDescription)")
        // Open the nine next to the two, then fold it (its badge reads "Stack Pane 2" open), then the 120.
        let nine = app.buttons.matching(NSPredicate(format: "label == 'Show 9 tabs in Pane 2'")).firstMatch
        if nine.waitForExistence(timeout: 5) {
            nine.tap()
            burst("\(p)-1-opening-nine")
            pause(1.4)
            attach("\(p)-2-nine-open")
            assertBadgesClear(app, "\(p) nine open")
            app.buttons.matching(NSPredicate(format: "label == 'Stack Pane 2'")).firstMatch.tap()
            pause(1.4)
        } else {
            XCTFail("the 9-tab pane's badge\n\(app.debugDescription)")
        }
        big.tap()
        burst("\(p)-3-opening-120")
        pause(2.0)
        attach("\(p)-4-120-open")
        assertBadgesClear(app, "\(p) 120 open")
    }

    @MainActor
    private func runZoom(dark: Bool) {
        let p = "zoom-\(dark ? "dark" : "light")"
        let app = launch("pane-stacks-adj-page", dark: dark)
        defer { app.terminate() }
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 60), "the page\n\(app.debugDescription)")
        pause(1.5)
        attach("\(p)-0-page")
        tabs.tap()
        for i in 0 ..< 6 { attach("\(p)-1-zoom-\(i)") }
        pause(1.2)
        attach("\(p)-2-grid")
        assertBadgesClear(app, "\(p) grid")
    }

    // MARK: Checks

    /// No two badges touch, and no badge touches any card's close button.
    @MainActor
    private func assertBadgesClear(_ app: XCUIApplication, _ when: String) {
        let screen = app.windows.firstMatch.frame
        let shown = badges(app).map(\.frame).filter { screen.contains(CGPoint(x: $0.midX, y: $0.midY)) }
        let closes = app.buttons.matching(NSPredicate(format: "label == 'Close'")).allElementsBoundByIndex
            .filter(\.exists).map(\.frame).filter { screen.contains(CGPoint(x: $0.midX, y: $0.midY)) }
        // The badge button carries 4 pt of tap room on each side; the drawn capsule is inside it.
        let drawn = shown.map { $0.insetBy(dx: 4, dy: 4) }
        for (i, a) in drawn.enumerated() {
            for b in drawn[(i + 1)...] where a.intersects(b) {
                XCTFail("\(when): badges overlap \(a) \(b)")
            }
            for c in closes where a.intersects(c.insetBy(dx: 4, dy: 4)) {
                XCTFail("\(when): a badge overlaps a close button \(a) \(c)")
            }
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ demo: String, dark: Bool, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-demo", demo,
                                "-AppleInterfaceStyle", dark ? "Dark" : "Light",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-devswitch.tabs.paneStacks", "on"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func badges(_ app: XCUIApplication) -> [XCUIElement] {
        app.buttons.matching(identifier: "tabs.stack.badge").allElementsBoundByIndex
            .filter { $0.exists && $0.isHittable }
            .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
    }

    @MainActor
    private func burst(_ name: String) {
        for i in 0 ..< 4 { attach("\(name)-\(i)") }
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private extension Array {
    /// The first `n` elements of this array repeated (`[2, 3].cycled(5)` is `[2, 3, 2, 3, 2]`).
    func cycled(_ n: Int) -> [Element] { (0..<n).map { self[$0 % count] } }
}
