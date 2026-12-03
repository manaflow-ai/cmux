import XCTest

/// The tab grid's pane stacks (Aziz's drawing, 2026-11-23: "clicking the v triggers morph that
/// shows all the tabs in that tab's pane via expansion"). A workspace laid out as the drawing
/// (`-cmux-mobile-demo pane-stacks`, DemoDriver): a pane of three (docs in front), a lone
/// terminal, a lone page, and a pane of two. Folded, the grid shows four cards, two of them in
/// glass encasements with a count badge; opening the first shows six. Each state is a screenshot
/// (the artifact's attachments); run with `video` for the morphs frame by frame:
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=PaneStacksUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class PaneStacksUITests: XCTestCase {
    override func setUp() {
        // Every state is a screenshot: one wrong count must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testA_LightOpenFoldAndReverse() {
        runDrawing(prefix: "light", dark: false)
    }

    @MainActor
    func testB_DarkOpenFoldAndReverse() {
        runDrawing(prefix: "dark", dark: true)
    }

    /// One pane of three: the grid's lone card, encased; opening it reflows into two columns.
    @MainActor
    func testC_LoneStack() {
        let app = launch("pane-stacks-lone", dark: false)
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["3 Tabs"].firstMatch.waitForExistence(timeout: 60), "the 3-tab grid\n\(app.debugDescription)")
        pause(2.0)
        attach("lone-0-folded")
        XCTAssertEqual(badges(app).count, 1, "one stack")
        badges(app)[0].tap()
        pause(1.4)
        attach("lone-1-open")
        XCTAssertEqual(closeButtons(app).count, 3, "every card closes")
        badges(app)[0].tap()
        pause(1.4)
        attach("lone-2-folded")
    }

    /// Thirteen more tabs: a pane of eight that opens past the screen, then the grid scrolls with
    /// the badges and encasements riding the cards.
    @MainActor
    func testD_ManyTabsScroll() {
        let app = launch("pane-stacks-many", dark: true)
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["19 Tabs"].firstMatch.waitForExistence(timeout: 60), "the 19-tab grid\n\(app.debugDescription)")
        pause(2.0)
        attach("many-0-folded")
        XCTAssertEqual(badges(app).count, 3, "three stacks")
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            .press(forDuration: 0.01, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)))
        pause(1.5)
        attach("many-1-scrolled")
        // The agents pane's badge, wherever it is now.
        if let agents = badges(app).first(where: { $0.label.contains("8 tabs") }) {
            agents.tap()
            pause(1.6)
            attach("many-2-agents-open")
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                .press(forDuration: 0.01, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
            pause(1.5)
            attach("many-3-agents-open-scrolled")
        } else {
            XCTFail("the Agents pane's badge\n\(app.debugDescription)")
        }
    }

    // MARK: Dev switch (`devswitch.tabs.paneStacks` on|off)

    /// Stacks off: the same seven tabs, each its own card, no encasement and no badge.
    @MainActor func testF_StacksOff_Light() { runStacksOff(dark: false) }
    @MainActor func testF_StacksOff_Dark() { runStacksOff(dark: true) }

    /// The switch flipped live on the open grid (the demo writes it as Settings does): off, on,
    /// off, on, every 4 s with no relaunch. A frame each second.
    @MainActor
    func testG_LiveSwitch() {
        let app = launch("pane-stacks-switches", dark: false)
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["7 Tabs"].firstMatch.waitForExistence(timeout: 60), "the 7-tab grid\n\(app.debugDescription)")
        var sawOff = false, sawOn = false
        for second in 0 ..< 22 {
            attach("live-\(String(format: "%02d", second))")
            let count = badges(app).count
            if count == 0 { sawOff = true } else if count == 2 { sawOn = true }
            pause(1.0)
        }
        XCTAssertTrue(sawOn, "stacks shown at some point")
        XCTAssertTrue(sawOff, "stacks switched off live, no relaunch")
    }

    @MainActor
    private func runStacksOff(dark: Bool) {
        let p = "off-\(dark ? "dark" : "light")"
        let app = launch("pane-stacks", dark: dark, extra: ["-devswitch.tabs.paneStacks", "off"])
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["7 Tabs"].firstMatch.waitForExistence(timeout: 60), "the 7-tab grid\n\(app.debugDescription)")
        pause(2.0)
        attach("\(p)-0-grid")
        XCTAssertEqual(badges(app).count, 0, "no stacks\n\(app.debugDescription)")
        XCTAssertEqual(closeButtons(app).count, 6, "six cards on screen (logs, the seventh, is below)")
    }

    // MARK: The drawing

    @MainActor
    private func runDrawing(prefix p: String, dark: Bool) {
        let app = launch("pane-stacks", dark: dark)
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["7 Tabs"].firstMatch.waitForExistence(timeout: 60), "the 7-tab grid\n\(app.debugDescription)")
        pause(2.0)
        attach("\(p)-0-folded")
        // Four cards: two stacks (badges) and two lone tabs (close buttons).
        XCTAssertEqual(badges(app).count, 2, "two stacks\n\(app.debugDescription)")
        XCTAssertEqual(closeButtons(app).count, 4, "every card closes, the two stacks' too")
        let folded = closeCorners(app)

        // Open the first pane: six cards.
        badges(app)[0].tap()
        burst("\(p)-1-opening")
        pause(1.0)
        attach("\(p)-2-open")
        XCTAssertEqual(closeButtons(app).count, 6, "docs, zsh, build, server, cmux.com and tests")
        XCTAssertEqual(badges(app)[0].value as? String, "Open")

        // Fold it again: the four cards come back to their places.
        badges(app)[0].tap()
        burst("\(p)-3-folding")
        pause(1.0)
        attach("\(p)-4-folded-again")
        assertSame(closeCorners(app), folded, "after folding")

        // Reversed mid-flight: open, then fold 120 ms in; it lands folded.
        badges(app)[0].tap()
        pause(0.12)
        badges(app)[0].tap()
        burst("\(p)-5-reversed")
        pause(1.0)
        attach("\(p)-6-reversed-rest")
        assertSame(closeCorners(app), folded, "after a reversed open")

        // Both open: nine… the second pane's two as well (seven cards).
        badges(app)[0].tap()
        pause(1.2)
        badges(app)[1].tap()
        pause(1.2)
        attach("\(p)-7-both-open")
        // Seven cards in four rows: logs, the seventh, is below the screen on a 402 pt phone,
        // so the close buttons on screen are zsh's, build's, server's and cmux.com's.
        XCTAssertEqual(closeButtons(app).count, 6, "every card on screen")
        XCTAssertEqual(badges(app).count, 2, "both stacks keep their badge, open")

        // A tab inside an open stack opens; back on the grid the stack is still open, that tab in place.
        let build = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'build'")).firstMatch
        XCTAssertTrue(build.waitForExistence(timeout: 5), "build's card\n\(app.debugDescription)")
        build.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "build's page\n\(app.debugDescription)")
        pause(1.0)
        attach("\(p)-8-build-page")
        tabs.tap()
        pause(1.5)
        attach("\(p)-9-back-on-grid")

        // Fold the first pane while build (not its front) is the active tab: build becomes the front.
        badges(app)[0].tap()
        pause(1.2)
        attach("\(p)-10-folded-on-build")
        // The encasement itself also opens and folds: tap its rim below the first card.
        let tapRim = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        if let first = badges(app).first {
            // 3 pt above the card, inside the encasement's padding (the badge sits 4 pt into the card).
            let f = first.frame
            tapRim.withOffset(CGVector(dx: f.minX + 40, dy: f.minY - 7)).tap()
            pause(1.2)
            attach("\(p)-11-rim-tap")
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ demo: String, dark: Bool, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-demo", demo,
                                "-AppleInterfaceStyle", dark ? "Dark" : "Light",
                                // The app's own Appearance setting (RootView applies it to its windows).
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"] + extra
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
    private func closeButtons(_ app: XCUIApplication) -> [XCUIElement] {
        let screen = app.windows.firstMatch.frame
        return app.buttons.matching(NSPredicate(format: "label == 'Close'")).allElementsBoundByIndex
            .filter { $0.exists && screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
    }

    @MainActor
    private func closeCorners(_ app: XCUIApplication) -> [CGPoint] {
        closeButtons(app).map { CGPoint(x: $0.frame.midX.rounded(), y: $0.frame.midY.rounded()) }
            .sorted { ($0.y, $0.x) < ($1.y, $1.x) }
    }

    private func assertSame(_ now: [CGPoint], _ before: [CGPoint], _ when: String) {
        XCTAssertEqual(now.count, before.count, "\(when): \(now) was \(before)")
        for (a, b) in zip(now, before) {
            XCTAssertLessThanOrEqual(max(abs(a.x - b.x), abs(a.y - b.y)), 1, "\(when): \(now) was \(before)")
        }
    }

    /// Screenshots as fast as XCUITest takes them through a morph (the video has every frame).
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
