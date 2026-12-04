import XCTest

/// The tab grid's top controls (Workspaces back, More) are the same glass circles as its
/// bottom bar (+ and Done): one toolbar size, top and bottom. They were 36 pt over a 48 pt
/// bottom bar (person, 2026-11-05: "the top toolbar buttons ... are too small, they should
/// match the sizes at the bottom"). Mock data, workspace `ws-cmux`.
final class GridToolbarSizeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTopControlsMatchTheBottomBar() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The bottom thumb row's grid (`shell.toolbarPlacement` bottom); the top placement's is below.
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-devswitch.shell.toolbarPlacement", "bottom"]
        app.launch()

        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()

        let tabsButton = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabsButton.waitForExistence(timeout: 15), "tabs button\n\(app.debugDescription)")
        let pageBar = tabsButton.frame
        tabsButton.tap()

        // Several elements share these labels (the root tab bar's Workspaces, a parked page's
        // More): take the one on screen in the grid's top row or bottom bar.
        let screen = app.windows.firstMatch.frame
        func control(_ label: String, top: Bool) -> XCUIElement? {
            app.buttons.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex.first { e in
                let f = e.frame
                guard e.exists, f.width > 0, f.minX >= 0, f.maxX <= screen.maxX + 1 else { return false }
                return top ? f.maxY < screen.height * 0.2 : f.minY > screen.height * 0.8
            }
        }
        var back: XCUIElement?, more: XCUIElement?, done: XCUIElement?
        // The grid's zoom settles: wait for the top row to rest on one line, then measure.
        let settled = expectation(for: NSPredicate { _, _ in
            back = control("Workspaces", top: true)
            more = control("More", top: true)
            done = control("Done", top: false)
            guard let b = back, let m = more, done != nil else { return false }
            return abs(b.frame.midY - m.frame.midY) < 1
        }, evaluatedWith: nil)
        wait(for: [settled], timeout: 15)
        guard let back, let more, let done else { return XCTFail("grid controls\n\(app.debugDescription)") }
        attach(app, "grid")

        let bottom = done.frame
        print("CMUX_MOBILE_UI_SIZES page-tabs=\(pageBar.size) back=\(back.frame.size) more=\(more.frame.size) done=\(bottom.size)")
        // Height is the toolbar size (the bottom bar's Done reports its row's width, not its
        // circle's, so widths are not compared across bars).
        for (name, top) in [("Workspaces", back.frame), ("More", more.frame)] {
            XCTAssertEqual(top.height, bottom.height, accuracy: 1, "\(name) is \(top.size), the bottom bar's Done is \(bottom.size)")
            XCTAssertGreaterThanOrEqual(top.height, 44, "\(name) is under the 44 pt minimum hit target")
        }
        // Back is a circle, as wide as it is tall.
        XCTAssertEqual(back.frame.width, back.frame.height, accuracy: 1, "Workspaces is \(back.frame.size)")
        // Back and More share one row.
        XCTAssertEqual(back.frame.midY, more.frame.midY, accuracy: 1)

        // The same grid in the other appearance, for the before and after pictures.
        let appearance = XCUIDevice.shared.appearance
        XCUIDevice.shared.appearance = appearance == .dark ? .light : .dark
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        attach(app, appearance == .dark ? "grid-light" : "grid-dark")
        XCUIDevice.shared.appearance = appearance
    }

    /// One toolbar at the top (`shell.toolbarPlacement` top): Workspaces, New and Done share the
    /// grid's top row, all one 48 pt circle size, and nothing is left at the bottom edge.
    @MainActor
    func testTopPlacementPutsNewAndDoneInTheTopRow() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-devswitch.shell.toolbarPlacement", "top"]
        app.launch()

        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let tabsButton = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabsButton.waitForExistence(timeout: 15), "tabs button\n\(app.debugDescription)")
        tabsButton.tap()

        let screen = app.windows.firstMatch.frame
        func control(_ label: String) -> XCUIElement? {
            app.buttons.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex.first { e in
                let f = e.frame
                return e.exists && f.width > 0 && f.minX >= 0 && f.maxX <= screen.maxX + 1 && f.maxY < screen.height * 0.2
            }
        }
        var back: XCUIElement?, new: XCUIElement?, done: XCUIElement?
        let settled = expectation(for: NSPredicate { _, _ in
            back = control("Workspaces")
            new = control("New") ?? control("New Tab")
            done = control("Done")
            guard let b = back, let n = new, let d = done else { return false }
            return abs(b.frame.midY - n.frame.midY) < 1 && abs(b.frame.midY - d.frame.midY) < 1
        }, evaluatedWith: nil)
        wait(for: [settled], timeout: 15)
        guard let back, let new, let done else { return XCTFail("grid top row\n\(app.debugDescription)") }
        attach(app, "grid-top")
        print("CMUX_MOBILE_UI_SIZES top back=\(back.frame) new=\(new.frame) done=\(done.frame)")
        for (name, f) in [("New", new.frame), ("Done", done.frame)] {
            XCTAssertEqual(f.height, back.frame.height, accuracy: 1, "\(name) is \(f.size), Workspaces is \(back.frame.size)")
            XCTAssertGreaterThanOrEqual(f.height, 44, "\(name) is under the 44 pt minimum hit target")
        }
        // New, then Done, on the trailing side; Done 20 pt from the edge.
        XCTAssertLessThan(new.frame.maxX, done.frame.minX)
        XCTAssertEqual(done.frame.maxX, screen.maxX - 20, accuracy: 2)
        // No bottom bar and no More: Close All Tabs is Done's touch and hold.
        XCTAssertFalse(app.buttons["tabs.overview.more"].exists, "More is gone with the toolbar at the top")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == 'Done'")).allElementsBoundByIndex
            .contains { $0.frame.minY > screen.height * 0.8 }, "nothing at the bottom edge")
        done.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Close All Tabs"].firstMatch.waitForExistence(timeout: 5), "Done's hold menu\n\(app.debugDescription)")
        attach(app, "grid-top-done-hold")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
