import XCTest

/// The horizontal tabs' quick slide prototypes (developer switch `devswitch.tabs.quickSlide`): each
/// one is driven, in one gesture, from the first tab of a pane to its last tab, and then to New
/// Tab, with 3, 12 and 40 tabs, in light and dark. Screens at rest and after each jump; with the
/// fleet step's `video`, the whole run (the gestures themselves: each one holds a second before it
/// lifts, logged as `CMUX_QS_HOLD`, so the held frame can be cut from the recording).
///
/// Mock data: `CMUX_MOBILE_MOCK_STRIP=1` and `CMUX_MOBILE_MOCK_STRIP_TABS=N` put `ws-strip` first,
/// its first pane holding `t-strip-g0` ... `t-strip-g<N-1>` (the last titled "Last tab").
final class QuickSlideUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    // MARK: rail: an index rail on the trailing edge (Contacts)

    @MainActor func testRailLight3() throws { try run("rail", "light", 3) }
    @MainActor func testRailDark3() throws { try run("rail", "dark", 3) }
    @MainActor func testRailLight12() throws { try run("rail", "light", 12) }
    @MainActor func testRailDark12() throws { try run("rail", "dark", 12) }
    @MainActor func testRailLight40() throws { try run("rail", "light", 40) }
    @MainActor func testRailDark40() throws { try run("rail", "dark", 40) }

    // MARK: scrub: hold the strip, slide along it

    @MainActor func testScrubLight3() throws { try run("scrub", "light", 3) }
    @MainActor func testScrubDark3() throws { try run("scrub", "dark", 3) }
    @MainActor func testScrubLight12() throws { try run("scrub", "light", 12) }
    @MainActor func testScrubDark12() throws { try run("scrub", "dark", 12) }
    @MainActor func testScrubLight40() throws { try run("scrub", "light", 40) }
    @MainActor func testScrubDark40() throws { try run("scrub", "dark", 40) }

    // MARK: drop: pull the strip down into a drawer of tiles

    @MainActor func testDropLight3() throws { try run("drop", "light", 3) }
    @MainActor func testDropDark3() throws { try run("drop", "dark", 3) }
    @MainActor func testDropLight12() throws { try run("drop", "light", 12) }
    @MainActor func testDropDark12() throws { try run("drop", "dark", 12) }
    @MainActor func testDropLight40() throws { try run("drop", "light", 40) }
    @MainActor func testDropDark40() throws { try run("drop", "dark", 40) }

    // MARK: fling: the strip without its one-chip cap

    @MainActor func testFlingLight3() throws { try run("fling", "light", 3) }
    @MainActor func testFlingDark3() throws { try run("fling", "dark", 3) }
    @MainActor func testFlingLight12() throws { try run("fling", "light", 12) }
    @MainActor func testFlingDark12() throws { try run("fling", "dark", 12) }
    @MainActor func testFlingLight40() throws { try run("fling", "light", 40) }
    @MainActor func testFlingDark40() throws { try run("fling", "dark", 40) }

    // MARK: dock: hold the strip; a fisheye dock with a live preview, landing into the tab

    @MainActor func testDockLight3() throws { try run("dock", "light", 3) }
    @MainActor func testDockDark3() throws { try run("dock", "dark", 3) }
    @MainActor func testDockLight12() throws { try run("dock", "light", 12) }
    @MainActor func testDockDark12() throws { try run("dock", "dark", 12) }
    @MainActor func testDockLight40() throws { try run("dock", "light", 40) }
    @MainActor func testDockDark40() throws { try run("dock", "dark", 40) }

    // MARK: I42: the dock with Release's values (cmux INTERNAL, the App Store)

    /// Release starts on the dock (`CmuxMobilePreferences.defaultQuickSlide`) with the bottom thumb
    /// row (`shell.toolbarPlacement`'s Release default): one gesture still reaches the last tab and New Tab.
    @MainActor func testReleaseValuesDockLight12() throws { try run("dock", "light", 12, placement: "bottom") }
    @MainActor func testReleaseValuesDockDark12() throws { try run("dock", "dark", 12, placement: "bottom") }

    // MARK: I22: the dock's polish (Aziz, 2026-12-03)

    @MainActor func testDockDark50() throws { try run("dock", "dark", 50) }
    @MainActor func testDockLight50() throws { try run("dock", "light", 50) }

    /// 50 tabs from the first, in one gesture: the finger goes to the right edge and rests there;
    /// the row scrolls on, faster the longer it rests, to the last tab. Shots while it scrolls,
    /// and the frame timing of the whole hold.
    @MainActor func testDockEdgeScroll50() throws {
        let name = "dock-edge-dark-50"
        let app = open(mode: "dock", appearance: "dark", tabs: 50)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15))
        pause(1.0)
        let s = strip.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let at = { (x: CGFloat) in origin.withOffset(CGVector(dx: x, dy: s.midY)) }
        // The last tab's spot once the row has scrolled to its end.
        let viewport = app.frame.width - 32, count: CGFloat = 51
        let lastTab = 16 + (count - 1.5) * 16 - (count * 16 - viewport)
        hold(name, press: 0.7)
        var marks: [String: Double] = ["start": Date().timeIntervalSince1970]
        at(app.frame.midX).press(forDuration: 0.7, thenDragTo: at(lastTab), withVelocity: 300, thenHoldForDuration: 3.0)
        marks["lifted"] = Date().timeIntervalSince1970
        pause(1.5)
        let value = strip.value as? String ?? "-"
        print("CMUX_QS_TRACE \(name) \(value)")
        attach(name: "frames-\(name)", text: value)
        attach(name: "marks-\(name)", text: "{\"start\": \(marks["start"]!), \"lifted\": \(marks["lifted"]!)}")
        shot(app, "\(name)-landed")
        XCTAssertEqual(activeID(app), "t-strip-g49", "edge scroll reaches the last of 50 tabs in one gesture: \(value)")
        // And back to the first, from the left edge.
        let firstTab: CGFloat = 16 + 0.5 * 16
        at(app.frame.midX).press(forDuration: 0.7, thenDragTo: at(firstTab), withVelocity: 300, thenHoldForDuration: 3.0)
        pause(1.5)
        shot(app, "\(name)-back-first")
        XCTAssertEqual(activeID(app), "t-strip-g0", "and back to the first: \(strip.value as? String ?? "-")")
    }

    /// Lifting on New Tab: the strip glides to the chip at the end, then its menu opens. Screens
    /// every 40 ms from the lift (the video has every frame).
    @MainActor func testDockOntoNewTabGlides() throws {
        let name = "dock-newtab-dark-12"
        let app = open(mode: "dock", appearance: "dark", tabs: 12)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15))
        pause(1.0)
        let s = strip.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let cell = (app.frame.width - 32) / 13
        hold(name, press: 0.7)
        origin.withOffset(CGVector(dx: app.frame.midX, dy: s.midY)).press(
            forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: 16 + 12.5 * cell, dy: s.midY)),
            withVelocity: 400, thenHoldForDuration: 0.6)
        print("CMUX_QS_LIFT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        for i in 0..<8 { shot(app, "\(name)-lift-\(String(format: "%02d", i))") }
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 3), "the New Tab menu opens after the glide")
        shot(app, "\(name)-menu")
        print("CMUX_QS_TRACE \(name) \(strip.value as? String ?? "-")")
    }

    /// The preview card held on terminals, agent chats and a browser page (the mixed pane), at the
    /// default text size and the largest, light and dark: the capsule's inset, and the page drawn
    /// at its real scale.
    @MainActor func testDockPreviewKindsDark() throws { try previews("dark", large: false) }
    @MainActor func testDockPreviewKindsLight() throws { try previews("light", large: false) }
    @MainActor func testDockPreviewKindsDarkLargeText() throws { try previews("dark", large: true) }
    @MainActor func testDockPreviewKindsLightLargeText() throws { try previews("light", large: true) }

    @MainActor
    private func previews(_ a: String, large: Bool) throws {
        let name = "dock-preview-\(a)\(large ? "-ax" : "")"
        let app = open(mode: "dock", appearance: a, tabs: 0, large: large)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15))
        // Every tab of the first pane visited once (fresh tabs too: the last ones never were).
        pause(2.0)
        let s = strip.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        // Every pane's tabs (six, one, two) and New Tab: the strip lists the whole workspace.
        let entries: CGFloat = 10
        let cell = (app.frame.width - 32) / entries
        let kinds = ["agent-wellbeing", "agent-ho", "agent-greeting", "terminal-zsh", "browser-docs", "terminal-long"]
        for (i, kind) in kinds.enumerated() {
            // Hold on tab i: the shot is taken while the finger rests on it.
            // The held card is cut from the step's video at the logged time (XCUITest takes no
            // screenshot while its own gesture holds); the landed page is shot after.
            let x = 16 + (CGFloat(i) + 0.5) * cell
            hold("\(name)-\(i)-\(kind)", press: 0.7)
            origin.withOffset(CGVector(dx: app.frame.midX, dy: s.midY)).press(
                forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: x, dy: s.midY)), withVelocity: 400, thenHoldForDuration: 1.4)
            pause(1.0)
            shot(app, "\(name)-\(i)-\(kind)-landed")
        }
    }

    // MARK: Slow side by side: the old strip and the dock, the same slow slide over 12 tabs

    @MainActor func testSlowScrubDark12() throws { try slow("scrub", "dark") }
    @MainActor func testSlowDockDark12() throws { try slow("dock", "dark") }
    @MainActor func testSlowDockLight12() throws { try slow("dock", "light") }

    /// Holds the strip, slides slowly (70 pt/s) from the middle to the last tab, holds there 1.2 s
    /// and lifts. Marks the start and the lift (wall clock, to cut the recording) and attaches the
    /// frame timing the app measured while it ran.
    @MainActor
    private func slow(_ mode: String, _ a: String) throws {
        let name = "slow-\(mode)-\(a)-12"
        let app = open(mode: mode, appearance: a, tabs: 12)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15))
        pause(1.0)
        let count = 13
        let s = strip.frame
        // The dock's track spans the screen 16 points in from each edge; the scrubber spans the strip.
        let trackStart: CGFloat = mode == "dock" ? 16 : s.minX + 10
        let trackWidth: CGFloat = mode == "dock" ? app.frame.width - 32 : s.width - 20
        let cell: CGFloat = trackWidth / CGFloat(count)
        let center = { (i: Int) -> CGFloat in trackStart + (CGFloat(i) + 0.5) * cell }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let at = { (x: CGFloat) in origin.withOffset(CGVector(dx: x, dy: s.midY)) }
        var marks: [String: Double] = ["start": Date().timeIntervalSince1970]
        at(app.frame.midX).press(forDuration: 0.7, thenDragTo: at(center(count - 2)), withVelocity: 70, thenHoldForDuration: 1.2)
        marks["lifted"] = Date().timeIntervalSince1970
        pause(1.5)
        let value = strip.value as? String ?? "-"
        print("CMUX_QS_SLOW \(name) \(value)")
        XCTAssertEqual(activeID(app), "t-strip-g11", "\(mode): the slow slide lands on the last tab")
        attach(name: "marks-\(name)", text: "{\"start\": \(marks["start"]!), \"lifted\": \(marks["lifted"]!), \"value\": \"\(value)\"}")
        shot(app, "\(name)-landed")
    }

    private func attach(name: String, text: String) {
        let a = XCTAttachment(string: text)
        a.name = "qs-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    /// The switch off: no quick slide, the strip as before.
    @MainActor func testOffHasNoQuickSlide() throws {
        let app = open(mode: "off", appearance: "dark", tabs: 12)
        XCTAssertTrue(app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 15))
        pause(1.0)
        XCTAssertFalse(app.descendants(matching: .any)["tabs.quickSlide"].exists, "no quick slide with the switch off")
        shot(app, "off-dark-12-rest")
    }

    // MARK: One run

    @MainActor
    private func run(_ mode: String, _ a: String, _ n: Int, placement: String = "top") throws {
        let name = placement == "top" ? "\(mode)-\(a)-\(n)" : "\(mode)-\(placement)-\(a)-\(n)"
        let app = open(mode: mode, appearance: a, tabs: n, placement: placement)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        let quick = app.descendants(matching: .any)["tabs.quickSlide"]
        XCTAssertTrue(quick.waitForExistence(timeout: 5), "the quick slide's VoiceOver element")
        XCTAssertEqual(quick.label, "Quick tab slider")
        pause(1.0)
        XCTAssertEqual(activeID(app), "t-strip-g0", "starts on the first tab")
        shot(app, "\(name)-01-rest")

        let last = "t-strip-g\(n - 1)"
        let entries = n + 1  // the tabs, then New Tab
        // To the last tab, in one gesture.
        try slide(app, mode: mode, to: n - 1, of: entries, from: 0, name: "\(name)-last")
        pause(1.2)
        print("CMUX_QS_TRACE \(name) last \(strip.value as? String ?? "-")")
        if mode == "dock" || mode == "scrub" { attach(name: "frames-\(name)-last", text: strip.value as? String ?? "-") }
        shot(app, "\(name)-03-landed-last")
        XCTAssertEqual(activeID(app), last, "\(mode): one gesture reaches the last tab of \(n)")
        XCTAssertTrue((strip.value as? String ?? "").contains("-> \(n - 1) of \(entries)"), "\(mode) last: \(strip.value ?? "-")")

        // Then to New Tab, in one gesture.
        try slide(app, mode: mode, to: n, of: entries, from: n - 1, name: "\(name)-new")
        pause(1.5)
        let value = strip.value as? String ?? "-"
        print("CMUX_QS_TRACE \(name) new \(value)")
        shot(app, "\(name)-04-new-tab")
        XCTAssertTrue(value.contains("-> \(n) of \(entries)"), "\(mode): one gesture reaches New Tab: \(value)")
    }

    /// One quick-slide gesture from entry `from` to entry `index` of `count`, holding a second at
    /// the end before it lifts (the video's held frame).
    @MainActor
    private func slide(_ app: XCUIApplication, mode: String, to index: Int, of count: Int, from: Int, name: String) throws {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let strip = app.descendants(matching: .any)["tabs.strip"].frame
        let at = { (x: CGFloat, y: CGFloat) in origin.withOffset(CGVector(dx: x, dy: y)) }
        switch mode {
        case "rail":
            let rail = app.descendants(matching: .any)["tabs.quickSlide"].frame
            let cell: CGFloat = (rail.height - 16) / CGFloat(count)
            let center = { (i: Int) -> CGFloat in rail.minY + 8 + (CGFloat(i) + 0.5) * cell }
            hold(name, press: 0.1)
            at(rail.midX, center(from)).press(forDuration: 0.1, thenDragTo: at(rail.midX, center(index)),
                                               withVelocity: 500, thenHoldForDuration: 1.0)
        case "scrub":
            let cell: CGFloat = (strip.width - 20) / CGFloat(count)
            let center = { (i: Int) -> CGFloat in strip.minX + 10 + (CGFloat(i) + 0.5) * cell }
            hold(name, press: 0.7)
            at(app.frame.midX, strip.midY).press(forDuration: 0.7, thenDragTo: at(center(index), strip.midY),
                                                  withVelocity: 400, thenHoldForDuration: 1.0)
        case "dock":
            // The dock's track runs across the screen, 16 points in from each edge, at least 16 points
            // an entry: past 22 entries it runs on past the screen and a finger at an edge scrolls it
            // (`QuickSlideDockScroll`). The far end's entries are on screen once it has scrolled there.
            let viewport = app.frame.width - 32
            let length = max(viewport, CGFloat(count) * 16)
            let cell: CGFloat = length / CGFloat(count)
            let maxScroll = length - viewport
            let center = { (i: Int) -> CGFloat in 16 + (CGFloat(i) + 0.5) * cell - (index > from ? maxScroll : 0) }
            hold(name, press: 0.7)
            at(app.frame.midX, strip.midY).press(forDuration: 0.7, thenDragTo: at(center(index), strip.midY),
                                                  withVelocity: 400, thenHoldForDuration: maxScroll > 0 ? 2.5 : 1.0)
        case "drop":
            // A short pull lifted above the drawer leaves it open: its tiles' frames, and the open
            // drawer's screen.
            at(app.frame.midX, strip.midY).press(forDuration: 0.05, thenDragTo: at(app.frame.midX, strip.maxY + 6),
                                                  withVelocity: 200, thenHoldForDuration: 0.2)
            pause(0.8)
            let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.quickSlide.tile.'")).allElementsBoundByIndex
            XCTAssertEqual(tiles.count, count, "the drawer lists every tab and New Tab\n\(app.debugDescription)")
            shot(app, "\(name)-02-drawer-open")
            guard tiles.indices.contains(index) else { return XCTFail("no tile \(index)") }
            let tile = tiles[index].frame
            // Closed again by a tap on the dimmed page under it.
            at(app.frame.midX, app.frame.maxY - 4).tap()
            pause(0.6)
            hold(name, press: 0.05)
            at(app.frame.midX, strip.midY).press(forDuration: 0.05, thenDragTo: at(tile.midX, tile.midY),
                                                  withVelocity: 600, thenHoldForDuration: 1.0)
        case "fling":
            if index == count - 1 {
                // New Tab: a slow drag out onto its chip, lifted still.
                hold(name, press: 0.05)
                at(app.frame.midX, strip.midY).press(forDuration: 0.05, thenDragTo: at(app.frame.midX - strip.width * 0.42, strip.midY),
                                                      withVelocity: 150, thenHoldForDuration: 0.6)
            } else {
                // A hard throw: to the end.
                hold(name, press: 0.02)
                at(app.frame.midX + 60, strip.midY).press(forDuration: 0.02, thenDragTo: at(app.frame.midX - 120, strip.midY),
                                                           withVelocity: 4000, thenHoldForDuration: 0)
            }
        default:
            XCTFail("unknown mode \(mode)")
        }
    }

    // MARK: Helpers

    @MainActor
    /// `placement`: `shell.toolbarPlacement`, passed on every launch: a launch argument's switch is
    /// stored, so a run that left `bottom` would otherwise carry it into the next test.
    private func open(mode: String, appearance: String, tabs: Int, large: Bool = false, placement: String = "top") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        // 0: the mixed pane (agents, terminals, a browser page).
        if tabs > 0 { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "\(tabs)" }
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.tabs.quickSlide", mode,
                                "-devswitch.shell.toolbarPlacement", placement]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    /// Logs when a gesture starts and when its end hold begins, to cut the held frame from the video.
    private func hold(_ name: String, press: TimeInterval) {
        print("CMUX_QS_HOLD \(name) start=\(String(format: "%.3f", Date().timeIntervalSince1970)) press=\(press)")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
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
