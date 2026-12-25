import XCTest

/// Frame times of the tabs button's zoom, from a terminal page to the tab
/// grid and back (Done), from the app's own CADisplayLink log
/// (`CMUX_TABS_FRAME_LOG=1`, CmuxTabsKit `TabZoomDriver`): per zoom, the tap
/// to the first frame it draws, the worst frame, and the frames longer than
/// 8.3 ms (120 Hz) and 16.7 ms (60 Hz). Each test prints one `TABZOOM_FRAMES`
/// line per zoom and a `TABZOOM_SUMMARY` line; run before and after a change
/// to the zoom on the same harness and compare.
///
/// Leo, 2026-11-22: "the button clicking is not smooth. it's not 120fps."
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=TabZoomFrameTimeUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class TabZoomFrameTimeUITests: XCTestCase {
    static let cycles = 6

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testTabsButtonZoomFrameTimes() throws {
        // A previous run's log on this simulator is not this run's.
        if let old = Self.logFile() { try? FileManager.default.removeItem(at: old) }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_TABS_FRAME_LOG"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()

        // Tab is in the default key row (Escape left it with Customize Keys).
        let keyRow = app.buttons["terminal.key.tab"]
        XCTAssertTrue(keyRow.waitForExistence(timeout: 30), "the terminal's key row\n\(app.debugDescription)")
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15), "the tabs button\n\(app.debugDescription)")
        let screen = app.windows.firstMatch.frame
        func done() -> XCUIElement? {
            app.buttons.matching(NSPredicate(format: "label == 'Done'")).allElementsBoundByIndex.first { e in
                // By its frame, not `isHittable`: asked in mid-zoom, that threw "Failed to determine
                // hittability ... Activation point invalid" and failed the test.
                guard e.exists else { return false }
                let frame = e.frame
                return !frame.isEmpty && frame.minY > screen.height * 0.8 && screen.intersects(frame)
            }
        }
        // A quiet second after launch, so the first zoom is not measured against launch work.
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))

        for cycle in 0 ..< Self.cycles {
            tabs.tap()
            var bar: XCUIElement?
            let deadline = Date().addingTimeInterval(10)
            while bar == nil, Date() < deadline {
                bar = done()
                if bar == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            }
            guard let bar else { return XCTFail("the grid's Done, cycle \(cycle)\n\(app.debugDescription)") }
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            // The glass bar can report Done with the whole bar's frame (38..364),
            // whose center is the "N Tabs" title: tap Done's own circle, 24 pt in
            // from the frame's trailing edge (TabOverview's bottom bar).
            let frame = bar.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.maxX - 24, dy: frame.midY)).tap()
            XCTAssertTrue(tabs.waitForExistence(timeout: 10) && keyRow.waitForExistence(timeout: 10),
                          "back on the terminal page, cycle \(cycle)\n\(app.debugDescription)")
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        }

        guard let file = Self.logFile(), let text = try? String(contentsOf: file, encoding: .utf8) else {
            return XCTFail("the app's Documents/tabs-zoom-frames.jsonl (CMUX_TABS_FRAME_LOG=1, a DEBUG build)")
        }
        let rows = text.split(separator: "\n").compactMap { line -> [String: Any]? in
            print("TABZOOM_FRAMES \(line)")
            return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
        let attachment = XCTAttachment(string: text)
        attachment.name = "tabs-zoom-frames.jsonl"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThanOrEqual(rows.count, Self.cycles * 2 - 1, "one log row per zoom\n\(text)")
        for direction in [true, false] {
            let mine = rows.filter { ($0["toOverview"] as? Bool) == direction }
            func doubles(_ key: String) -> [Double] { mine.compactMap { ($0[key] as? NSNumber)?.doubleValue } }
            func ints(_ key: String) -> Int { mine.compactMap { ($0[key] as? NSNumber)?.intValue }.reduce(0, +) }
            let frames = ints("frames")
            let line = String(format: "TABZOOM_SUMMARY direction=%@ zooms=%d frames=%d worst_ms=%.1f first_frame_ms_max=%.1f over_8_3ms=%d over_16_7ms=%d max_fps=%d",
                              direction ? "to_grid" : "to_page", mine.count, frames, doubles("worstMs").max() ?? 0,
                              doubles("firstFrameMs").max() ?? 0, ints("over8ms"), ints("over16ms"),
                              mine.compactMap { ($0["maxFPS"] as? NSNumber)?.intValue }.max() ?? 0)
            print(line)
            let summary = XCTAttachment(string: line)
            summary.name = "tabzoom-summary-\(direction ? "to-grid" : "to-page")"
            summary.lifetime = .keepAlways
            add(summary)
        }
    }

    /// A card of another tab opened from the grid (2026-12-14): the tapped tab's live page was
    /// built, and the page before it taken down, in the tap's frame, and the zoom's first frame
    /// came 160 to 730 ms after the tap. The card zooms as its picture now and the pages swap when
    /// it lands: the page that lands is the live one (its own controls answer), in both directions,
    /// and each card tap's frame times are printed (`TABZOOM_CARD`) and attached.
    @MainActor
    func testCardTapLandsOnTheLivePage() throws {
        if let old = Self.logFile() { try? FileManager.default.removeItem(at: old) }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_TABS_FRAME_LOG"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()

        // Tab is in the default key row (Escape left it with Customize Keys).
        let keyRow = app.buttons["terminal.key.tab"]
        XCTAssertTrue(keyRow.waitForExistence(timeout: 30), "the terminal's key row\n\(app.debugDescription)")
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15), "the tabs button\n\(app.debugDescription)")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        // The terminal's page is the one on screen when its key row is: a neighbouring page stays
        // in the accessibility tree one page width to the side. (Not `isHittable`: the row's last
        // key sits under the row's trailing fade and is never hittable.)
        let screen = app.windows.firstMatch.frame
        func terminalOnScreen() -> Bool { keyRow.exists && screen.contains(keyRow.frame) }

        /// Opens the grid and taps the first card on screen that `wanted` accepts.
        func open(_ wanted: (String) -> Bool, _ what: String) {
            tabs.tap()
            let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
            XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 10), "the grid's cards\n\(app.debugDescription)")
            RunLoop.current.run(until: Date().addingTimeInterval(1.0))
            guard let card = cards.allElementsBoundByIndex.first(where: { $0.isHittable && wanted($0.label) }) else {
                return XCTFail("\(what)\n\(app.debugDescription)")
            }
            // The card's upper half: clear of the bottom bar.
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
            RunLoop.current.run(until: Date().addingTimeInterval(1.6))
        }

        for cycle in 0 ..< 3 {
            open({ !$0.hasPrefix("zsh") }, "a card of another tab, cycle \(cycle)")
            XCTAssertTrue(tabs.waitForExistence(timeout: 10), "a page after the card tap, cycle \(cycle)\n\(app.debugDescription)")
            XCTAssertFalse(terminalOnScreen(), "the terminal's page was left, cycle \(cycle)\n\(app.debugDescription)")
            open({ $0.hasPrefix("zsh") }, "the terminal's card, cycle \(cycle)")
            XCTAssertTrue(keyRow.waitForExistence(timeout: 10) && terminalOnScreen(),
                          "the terminal's live page landed, cycle \(cycle)\n\(app.debugDescription)")
        }

        guard let file = Self.logFile(), let text = try? String(contentsOf: file, encoding: .utf8) else {
            return XCTFail("the app's Documents/tabs-zoom-frames.jsonl (CMUX_TABS_FRAME_LOG=1, a DEBUG build)")
        }
        let rows = text.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        let taps = rows.filter { ($0["toOverview"] as? Bool) == false }
        XCTAssertGreaterThanOrEqual(taps.count, 6, "one log row per card tap\n\(text)")
        func doubles(_ key: String) -> [Double] { taps.compactMap { ($0[key] as? NSNumber)?.doubleValue } }
        let line = String(format: "TABZOOM_CARD zooms=%d start_ms_max=%.1f start_ms_min=%.1f motion_over_16_7ms=%d motion_worst_ms=%.1f",
                          taps.count, doubles("startMs").max() ?? 0, doubles("startMs").min() ?? 0,
                          taps.compactMap { ($0["motionOver16ms"] as? NSNumber)?.intValue }.reduce(0, +), doubles("motionWorstMs").max() ?? 0)
        print(line)
        let summary = XCTAttachment(string: line + "\n" + text)
        summary.name = "tabzoom-card-taps"
        summary.lifetime = .keepAlways
        add(summary)
    }

    /// The composer focused and the keyboard up. The page bar sits under the
    /// status bar (#52370, `TabsKitTheme.Metrics.barEdge == .top`), so the
    /// keyboard never covers the tabs button: it stays one tap away above the
    /// keyboard, and that tap reaches the grid with the keyboard down (the
    /// terminal page hides its keyboard when the zoom takes it).
    @MainActor
    func testTabsButtonWithKeyboardUp() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()

        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the terminal's composer\n\(app.debugDescription)")
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15) && tabs.isHittable, "the tabs button before the keyboard")
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "keyboard up")
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let shown = XCTAttachment(screenshot: app.screenshot())
        shown.name = "keyboard-up"
        shown.lifetime = .keepAlways
        add(shown)
        XCTAssertTrue(tabs.exists && tabs.isHittable && tabs.frame.maxY < keyboard.frame.minY,
                      "the tabs button is above the keyboard (\(tabs.frame) vs \(keyboard.frame))\n\(app.debugDescription)")
        tabs.tap()
        let screen = app.windows.firstMatch.frame
        let done = app.buttons.matching(NSPredicate(format: "label == 'Done'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10), "the grid after one tap on Tabs with the keyboard up\n\(app.debugDescription)")
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let grid = XCTAttachment(screenshot: app.screenshot())
        grid.name = "grid-from-keyboard-up"
        grid.lifetime = .keepAlways
        add(grid)
        XCTAssertFalse(keyboard.exists && keyboard.frame.minY < screen.maxY, "the keyboard is down on the grid (\(keyboard.frame))")
    }

    /// The app's `Documents/tabs-zoom-frames.jsonl`, found in the booted simulator's data containers.
    static func logFile() -> URL? {
        guard let root = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] else { return nil }
        let candidates = ["Containers/Data/Application", "data/Containers/Data/Application"]
            .map { URL(fileURLWithPath: root).appendingPathComponent($0) }
        guard let base = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let apps = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return nil }
        let files = apps.map { $0.appendingPathComponent("Documents/tabs-zoom-frames.jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return files.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
    }
}
