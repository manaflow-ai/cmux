import XCTest

/// The Metal Workspaces list (`CMUX_METAL_LIST=1`) against today's UICollectionView list, with real touches: each
/// case runs on the old list, then on the Metal list in a new launch, and both must end alike.
///
/// Drag: a long press, then a move (XCUITest's press-then-drag; a simulated HID swipe opened the row menu on both
/// lists instead). Which hold and speed lift a row without opening the row menu is found on the UIKit list (a 0.8 s
/// hold and a slow move opened its menu, 2026-12-22): the first that reorders it is kept, and the Metal list gets the
/// same gesture. Cases of #87103: within a group (11), out of a group (4, 10), into a group's
/// header (6), within Pinned (13), and a drag to the screen's bottom edge that scrolls the list (1).
/// Scenes: swipe actions, the row menu's Rename, a fold and unfold, Pin and Unpin, a tap that opens a row.
///
/// Each step prints `CMUX_UI_MARK <case> <list> <wall time>`, so the run's video (`video`) cuts into side-by-side
/// clips (reports/metal-sidebar tools).
final class WorkspacesMetalParityUITests: XCTestCase {
    private static let ship = "workspace.group.grp_mock_ship"
    private static let docs = "workspace.group.grp_mock_docs"
    private static let lists = ["old", "metal"]
    /// A hold, then a move at a speed (points per second).
    struct Gesture: CustomStringConvertible {
        let hold: TimeInterval
        let speed: CGFloat
        var description: String { "hold \(hold) s, \(Int(speed)) pt/s" }
    }

    /// Tried in order on the UIKit list until one reorders it with no menu; kept for every later drag of the run.
    private static let gestures = [Gesture(hold: 0.6, speed: 400), Gesture(hold: 0.55, speed: 800),
                                   Gesture(hold: 1.2, speed: 1000), Gesture(hold: 0.7, speed: 250),
                                   Gesture(hold: 0.5, speed: 1500)]
    nonisolated(unsafe) private static var found: Gesture?

    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: Drag

    @MainActor func testDragWithinAGroup() {
        drag("within-group", from: "ws-web", to: { app in self.row(app, "ws-infra") }, dy: 0.8)
    }

    @MainActor func testDragOutOfAGroup() {
        drag("out-of-group", from: "ws-infra", to: { app in self.row(app, "ws-release") }, dy: 0.8)
    }

    @MainActor func testDragIntoAGroupsHeader() {
        drag("into-group", from: "ws-release", to: { app in self.element(app, Self.ship) }, dy: 0.5)
    }

    @MainActor func testDragWithinPinned() {
        drag("pinned", from: "ws-release", to: { app in self.row(app, "ws-design") }, dy: 0.8,
             env: ["CMUX_MOBILE_MOCK_PINNED_PARITY": "1"])
    }

    /// A row held at the screen's bottom edge: the list scrolls under it (autoscroll), then the row drops there.
    @MainActor func testDragToTheBottomEdgeScrolls() {
        for list in Self.lists {
            let app = launch(list, env: ["CMUX_LIST_BENCH": "open", "CMUX_LIST_BENCH_FIXTURES": "n50",
                                         "CMUX_LIST_BENCH_STILL": "top", "CMUX_LIST_BENCH_RENDERER": list])
            defer { app.terminate() }
            let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.lb-'"))
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 60), "\(list): the fixture's rows\n\(app.debugDescription)")
            pause(2)
            let before = order(app)
            // The first draggable row: the top row of the list's own section (after Needs You and Pinned).
            let first = rows.allElementsBoundByIndex.filter { $0.isHittable }.sorted { $0.frame.minY < $1.frame.minY }
            let from = try? XCTUnwrap(first.dropFirst(first.count / 3).first, "\(list): a row to lift")
            guard let from else { return }
            mark("autoscroll", list, "lift \(from.identifier)")
            let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.86))
            let gesture = Self.found ?? Self.gestures[0]
            from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: gesture.hold, thenDragTo: edge, withVelocity: XCUIGestureVelocity(gesture.speed),
                       thenHoldForDuration: 2.5)
            mark("autoscroll", list, "dropped")
            print("CMUX_UI_GESTURE autoscroll \(list) \(gesture)")
            XCTAssertFalse(menuShows(app), "\(list): the row menu opened instead of a drag")
            pause(2)
            let after = order(app)
            XCTAssertNotEqual(before, after, "\(list): the list scrolled and the row moved")
            shot(app, "autoscroll-\(list)")
            print("CMUX_UI_ORDER autoscroll \(list) before=\(before) after=\(after)")
        }
    }

    /// One drag on each list: `from` lifted, moved to `dy` (0 top, 1 bottom) of `to`, held, dropped. Both lists end
    /// in the same order, and not the order they started in.
    @MainActor
    private func drag(_ name: String, from: String, to target: @escaping (XCUIApplication) -> XCUIElement, dy: CGFloat,
                      env: [String: String] = [:]) {
        var ends: [String: [String]] = [:]
        for list in Self.lists {
            let app = launch(list, env: env)
            defer { app.terminate() }
            let source = row(app, from)
            XCTAssertTrue(source.waitForExistence(timeout: 30), "\(list): \(from)\n\(app.debugDescription)")
            let goal = target(app)
            XCTAssertTrue(goal.waitForExistence(timeout: 10), "\(list): the drop target\n\(app.debugDescription)")
            pause(1.5)
            let before = order(app)
            shot(app, "\(name)-\(list)-before")
            let end = goal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy))
            let start = source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            // The UIKit list picks the gesture once; every other drag uses it.
            let tries = list == "old" && Self.found == nil ? Self.gestures : [Self.found ?? Self.gestures[0]]
            var after = before
            for gesture in tries {
                mark(name, list, "lift")
                start.press(forDuration: gesture.hold, thenDragTo: end, withVelocity: XCUIGestureVelocity(gesture.speed),
                            thenHoldForDuration: 0.8)
                mark(name, list, "dropped")
                let menu = menuShows(app)
                if menu {
                    // Dismiss it: a tap on the dimmed screen above the menu.
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)).tap()
                    pause(1)
                }
                pause(2.5)
                after = order(app)
                print("CMUX_UI_GESTURE \(name) \(list) \(gesture) menu=\(menu) moved=\(after != before)")
                if !menu, after != before {
                    if list == "old" { Self.found = gesture }
                    break
                }
                XCTAssertTrue(tries.count > 1, "\(list): \(gesture) \(menu ? "opened the row menu" : "moved nothing")")
            }
            shot(app, "\(name)-\(list)-after")
            print("CMUX_UI_ORDER \(name) \(list) before=\(before) after=\(after)")
            XCTAssertNotEqual(before, after, "\(list): the drop moved \(from)")
            ends[list] = after
        }
        XCTAssertEqual(ends["metal"], ends["old"], "\(name): the Metal list ends as the UIKit list does")
    }

    // MARK: Scenes

    /// Swipe actions, Rename from the row menu, a group folded and unfolded, Pin and Unpin, a row opened: the same
    /// steps on each list, for the video.
    @MainActor func testScenes() {
        for list in Self.lists {
            let app = launch(list)
            defer { app.terminate() }
            let web = row(app, "ws-web")
            XCTAssertTrue(web.waitForExistence(timeout: 30), "\(list): rows\n\(app.debugDescription)")
            pause(1.5)

            mark("swipe", list, "start")
            web.swipeLeft()
            XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5), "\(list): swipe actions\n\(app.debugDescription)")
            pause(1.2)
            web.swipeRight()
            pause(1.2)

            mark("rename", list, "start")
            web.press(forDuration: 1.0)
            let rename = app.buttons["Rename"]
            XCTAssertTrue(rename.waitForExistence(timeout: 5), "\(list): the row menu\n\(app.debugDescription)")
            pause(0.6)
            rename.tap()
            pause(1.2)
            shot(app, "rename-\(list)")
            if app.alerts["Rename Workspace"].exists {
                app.alerts["Rename Workspace"].buttons["Cancel"].tap()
            } else {
                app.typeText("\n")
            }
            pause(1.2)

            mark("collapse", list, "fold")
            element(app, Self.ship).tap()
            pause(1.5)
            mark("collapse", list, "unfold")
            element(app, Self.ship).tap()
            pause(1.5)

            mark("pin", list, "pin")
            choose(app, on: row(app, "ws-web"), "Pin Workspace")
            pause(1.8)
            mark("pin", list, "unpin")
            choose(app, on: row(app, "ws-web"), "Unpin Workspace")
            pause(1.8)

            mark("select", list, "open")
            row(app, "ws-infra").tap()
            pause(1.5)
            let back = app.navigationBars.buttons.firstMatch
            if back.waitForExistence(timeout: 5) { back.tap() }
            pause(1.5)
            mark("select", list, "back")
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ list: String, env: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_GROUPS"] = "1"
        if list == "metal" { app.launchEnvironment["CMUX_METAL_LIST"] = "1" }
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmux-mobile-fresh-group-folds"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.buttons.matching(identifier: "workspace.row.\(id)").firstMatch
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Rows and group headers on screen, top to bottom (groups as `[name]`).
    @MainActor
    private func order(_ app: XCUIApplication) -> [String] {
        let pieces = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.' OR identifier BEGINSWITH 'workspace.group.'"))
            .allElementsBoundByIndex
            .filter { $0.exists && !$0.frame.isEmpty && $0.frame.minY > 0 && $0.frame.maxY < app.frame.maxY }
        var seen: Set<String> = []
        return pieces.sorted { $0.frame.minY < $1.frame.minY }.compactMap { piece in
            let id = piece.identifier
            guard seen.insert(id).inserted else { return nil }
            return id.hasPrefix("workspace.group.") ? "[\(id.dropFirst("workspace.group.".count))]"
                : String(id.dropFirst("workspace.row.".count))
        }
    }

    @MainActor
    private func menuShows(_ app: XCUIApplication) -> Bool {
        app.buttons["Close Workspace"].exists || app.buttons["Pin Workspace"].exists || app.buttons["Unpin Workspace"].exists
    }

    @MainActor
    private func choose(_ app: XCUIApplication, on row: XCUIElement, _ title: String) {
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(row)")
        row.press(forDuration: 1.0)
        let item = app.buttons[title].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the row menu offers \(title)\n\(app.debugDescription)")
        item.tap()
    }

    private func mark(_ name: String, _ list: String, _ step: String) {
        print("CMUX_UI_MARK \(name) \(list) \(step) \(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
