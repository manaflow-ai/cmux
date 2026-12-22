import XCTest

/// The tab grid's Safari bottom bar: (+) bottom-left, "N Tabs" in the middle and Done (✓)
/// bottom-right, in every toolbar placement. The top placement (#73872) had moved (+) and Done into
/// the grid's top row and the count into the header; Aziz, 2026-12-04: "the position of the +
/// shouldn't have been changed; it should remain in the bottom left", and "where did the other
/// items in the Safari-style layout go? there was an N tabs label and checkmark".
///
/// One tab, two and fifty ("1 Tab", "2 Tabs", "50 Tabs"), light and dark, top and bottom
/// placement, each a screenshot. It finds the bar's items by their labels, so the same file runs on
/// a build from before the top toolbar as the reference:
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=GridBottomBarUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class GridBottomBarUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testTopLight() { walk(placement: "top", appearance: "light") }
    @MainActor func testTopDark() { walk(placement: "top", appearance: "dark") }
    @MainActor func testBottomLight() { walk(placement: "bottom", appearance: "light") }
    @MainActor func testBottomDark() { walk(placement: "bottom", appearance: "dark") }

    /// The release and web workspaces have fixed tabs. The strip fixture generates
    /// a single pane containing exactly the requested number of tabs.
    static let cases: [(count: Int, workspace: String)] = [
        (1, "ws-release"), (2, "ws-web"), (50, "ws-strip"),
    ]

    @MainActor
    private func walk(placement: String, appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        for c in Self.cases {
            let p = "\(placement)-\(appearance)-\(c.count)"
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
            if c.workspace == "ws-strip" { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "\(c.count)" }
            app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                    "-cmuxMobile.settings.appearance", appearance,
                                    "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                    "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                    "-devswitch.shell.toolbarPlacement", placement]
            app.launch()
            app.passFirstRunSetup()
            guard openWorkspace(app, c.workspace) else {
                XCTFail("\(p): could not open \(c.workspace)\n\(app.debugDescription)")
                app.terminate()
                continue
            }
            let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
            XCTAssertTrue(tabs.waitForExistence(timeout: 20), "\(p): Tabs\n\(app.debugDescription)")
            tabs.tap()
            _ = app.staticTexts["workspace.grid.title"].waitForExistence(timeout: 10)
            pause(1.5)
            assertBottomBar(app, count: c.count, p)
            shot(app, "\(p)")
            app.terminate()
        }
    }

    /// (+) at the bottom-left, "N Tabs" in the middle and Done at the bottom-right, on one row in
    /// the bottom fifth; nothing of the bar in the top row, where More is.
    @MainActor
    private func assertBottomBar(_ app: XCUIApplication, count n: Int, _ p: String) {
        let screen = app.windows.firstMatch.frame
        let low = screen.height * 0.8
        func onBar(_ e: XCUIElement) -> Bool { e.exists && e.frame.width > 0 && e.frame.minY > low }
        // The narrowest match: the bar's glass group can carry a button's label across the whole row.
        func button(_ format: String) -> XCUIElement? {
            app.buttons.matching(NSPredicate(format: format)).allElementsBoundByIndex.filter(onBar).min { $0.frame.width < $1.frame.width }
        }
        let new = button("label == 'New' OR label == 'New Tab'")
        let text = n == 1 ? "1 Tab" : "\(n) Tabs"
        let count = app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", text)).allElementsBoundByIndex.first(where: onBar)
        // Done's accessibility frame can span the bar's glass, (+) to Done, while its checkmark is
        // drawn at the right end (the pre-#73872 build reports it the same way): its trailing edge
        // is the check.
        let done = button("label == 'Done'")
        print("CMUX_GRID_BAR \(p) new=\(new?.frame ?? .zero) count=\(count?.frame ?? .zero) done=\(done?.frame ?? .zero)")
        guard let new, let count, let done else {
            return XCTFail("\(p): the bottom bar's (+), \"\(text)\" and Done\n\(app.debugDescription)")
        }
        XCTAssertLessThan(new.frame.maxX, screen.width * 0.3, "\(p): (+) at the bottom-left")
        XCTAssertEqual(count.frame.midX, screen.midX, accuracy: 4, "\(p): the count in the middle")
        XCTAssertEqual(done.frame.maxX, screen.width - new.frame.minX, accuracy: 2, "\(p): Done at the bottom-right, as far in as (+)\n\(app.debugDescription)")
        XCTAssertEqual(new.frame.midY, done.frame.midY, accuracy: 1, "\(p): (+) and Done on one row")
        XCTAssertEqual(count.frame.midY, done.frame.midY, accuracy: 2, "\(p): the count on that row")
        // The top row keeps More; neither (+) nor Done is up there.
        let top = screen.height * 0.2
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == 'New' OR label == 'New Tab' OR label == 'Done'"))
            .allElementsBoundByIndex.contains { $0.exists && $0.frame.width > 0 && $0.frame.maxY < top }, "\(p): no (+) or Done in the top row")
        XCTAssertTrue(app.buttons["More"].firstMatch.exists, "\(p): More in the top row")
    }

    /// Opens a workspace from the Workspaces list, scrolling to its row, and taps the row where it
    /// is drawn. Not by `isHittable`: the list screen's tree holds a full-screen "Toolbar" element
    /// over every row, so no row ever reads as hittable though a touch there opens it.
    @MainActor
    private func openWorkspace(_ app: XCUIApplication, _ id: String) -> Bool {
        let row = app.buttons["workspace.row.\(id)"]
        guard app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30) else { return false }
        for _ in 0..<8 where !onScreen(app, row) {
            app.swipeUp(velocity: .slow)
            pause(0.4)
        }
        guard onScreen(app, row) else { return false }
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        return true
    }

    /// The row is drawn whole between the top row and what floats over the list's bottom (the
    /// new-task field, the tab bar).
    @MainActor
    private func onScreen(_ app: XCUIApplication, _ row: XCUIElement) -> Bool {
        guard row.exists else { return false }
        let frame = row.frame
        let floating = [app.otherElements["workspaces.inlineComposer"].firstMatch, app.tabBars.firstMatch]
        let bottom = floating.filter(\.exists).map(\.frame.minY).min() ?? app.windows.firstMatch.frame.maxY
        return !frame.isEmpty && frame.minY >= 62 && frame.maxY <= bottom
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "gridbar-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
