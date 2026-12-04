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

    /// The mock workspaces: `release 0.64` (one zsh tab), `cmux.com` (an agent and a terminal) and
    /// `strip` with 47 generated tabs in its first pane beside its other three (`CMUX_MOBILE_MOCK_STRIP_TABS`).
    static let cases: [(count: Int, workspace: String, stripTabs: Int?)] = [
        (1, "ws-release", nil), (2, "ws-web", nil), (50, "ws-strip", 47),
    ]

    @MainActor
    private func walk(placement: String, appearance: String) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        for c in Self.cases {
            let p = "\(placement)-\(appearance)-\(c.count)"
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
            if let n = c.stripTabs { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "\(n)" }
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
        // The count is said once: the header's subtitle names the Mac, not "Mac · N tabs" again
        // (redundant-UI audit workspaces-23).
        let again = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", n == 1 ? "1 tab" : "\(n) tabs"))
            .allElementsBoundByIndex.filter { $0.exists && $0.frame.width > 0 && $0.frame.maxY < top }
        XCTAssertTrue(again.isEmpty, "\(p): the tab count only in the bottom bar, not in the top row: \(again.map(\.label))")
        let mac = app.staticTexts["workspace.grid.mac"]
        XCTAssertTrue(mac.exists && !mac.label.contains("·"), "\(p): the header's subtitle is the Mac's name alone (\(mac.exists ? mac.label : "none"))")
    }

    /// Opens a workspace from the Workspaces list, scrolling to its row.
    @MainActor
    private func openWorkspace(_ app: XCUIApplication, _ id: String) -> Bool {
        let row = app.buttons["workspace.row.\(id)"]
        guard app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30) else { return false }
        for _ in 0..<8 where !(row.exists && row.isHittable) {
            app.swipeUp(velocity: .slow)
            pause(0.4)
        }
        guard row.exists, row.isHittable else { return false }
        row.tap()
        return true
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
