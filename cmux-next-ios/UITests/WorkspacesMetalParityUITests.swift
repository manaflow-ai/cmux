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
    private static let gestures = [Gesture(hold: 0.6, speed: 400), Gesture(hold: 0.35, speed: 400),
                                   Gesture(hold: 0.55, speed: 800), Gesture(hold: 1.2, speed: 1000),
                                   Gesture(hold: 0.7, speed: 250)]
    /// Per list, the first gesture that reordered it (each list searches once per run).
    nonisolated(unsafe) private static var found: [String: Gesture] = [:]
    /// This test's marks, gesture results and orders, attached to the result (the console is not exported).
    nonisolated(unsafe) private var log: [String] = []

    override func tearDown() {
        let text = XCTAttachment(string: log.joined(separator: "\n"))
        text.name = "marks-\(name)"
        text.lifetime = .keepAlways
        add(text)
        super.tearDown()
    }

    private func note(_ line: String) {
        print(line)
        log.append(line)
    }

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

    /// Into a folded group: the row goes into the group and out of sight. The UIKit list's preview shrinks into the
    /// header's middle third (`drop(_:intoItemAt:rect:)`); the clip compares the Metal list's landing with it.
    @MainActor func testDragIntoAFoldedGroup() {
        drag("into-folded", from: "ws-release", to: { app in self.element(app, Self.ship) }, dy: 0.5,
             prepare: { app in self.setShip(app, expanded: false) }, cleanup: { app in self.setShip(app, expanded: true) })
    }

    /// Folds or opens the Ship group by its header, if it is not that way already (its value says "Expanded").
    @MainActor private func setShip(_ app: XCUIApplication, expanded: Bool) {
        let header = element(app, Self.ship)
        guard header.waitForExistence(timeout: 10) else { return }
        let isExpanded = (header.value as? String)?.localizedCaseInsensitiveContains("expanded") == true
        if isExpanded != expanded {
            header.tap()
            pause(1.5)
        }
    }

    @MainActor func testDragWithinPinned() {
        drag("pinned", from: "ws-release", to: { app in self.row(app, "ws-design") }, dy: 0.8,
             env: ["CMUX_MOBILE_MOCK_PINNED_PARITY": "1"])
    }

    /// A row held at the screen's bottom edge: the list scrolls under it (autoscroll), then the row drops there.
    /// PROBE (scratch, not for merge): a group folded and unfolded twice in each list, so a second unfold shows what
    /// the first one's wait was (the UIKit list's first unfold compiled SwiftUI's shaders, 300 to 677 ms, in f2 and f3).
    @MainActor func testProbeFoldTwice() {
        for list in Self.lists {
            let app = launch(list, env: ["CMUX_PROBE_TIMELINE": "1"])
            defer { app.terminate() }
            let web = row(app, "ws-web")
            XCTAssertTrue(web.waitForExistence(timeout: 30), "\(list): rows\n\(app.debugDescription)")
            pause(1.5)
            for rep in 0..<2 {
                mark("collapse\(rep)", list, "fold")
                element(app, Self.ship).tap()
                pause(1.5)
                mark("collapse\(rep)", list, "unfold")
                element(app, Self.ship).tap()
                pause(1.5)
            }
        }
    }

    /// PROBE (scratch, not for merge): the autoscroll clip ten times in each list, the app logging its timeline.
    @MainActor func testProbeAutoscrollRepeats() throws {
        var landed: [String: String] = [:]
        for rep in 0..<10 {
            for list in Self.lists {
                let app = launch(list, env: ["CMUX_LIST_BENCH": "open", "CMUX_LIST_BENCH_FIXTURES": "n50",
                                             "CMUX_LIST_BENCH_STILL": "top", "CMUX_LIST_BENCH_RENDERER": list, "CMUX_PROBE_TIMELINE": "1"])
                defer { app.terminate() }
                // Any type: the UIKit list's cell is a pop-up button to XCUITest.
                let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.lb-'"))
                XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 60), "\(list): the fixture's rows\n\(app.debugDescription)")
                pause(2)
                // The row comes from the list's own section, under its "Workspaces" title: Needs You and Pinned are other
                // lanes, where a drop at the bottom edge is refused (at 69ac7ef7 the pick lifted a pinned row and the
                // UIKit list rightly sent it back). The list is scrolled up, slowly so it rests, until the title is near
                // the top. On screen by frame, between the bar and the composer: the UIKit list's cells are never
                // `isHittable` to XCUITest (full-list views sit over the collection view), and the press goes to a
                // coordinate anyway.
                let window = app.windows.firstMatch.frame
                let titles = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Workspaces'"))
                let listTitle = { () -> XCUIElement? in
                    titles.allElementsBoundByIndex.first {
                        $0.elementType != .button && $0.elementType != .navigationBar
                            && $0.frame.minY > window.minY + 130 && $0.frame.maxY < window.maxY - 120
                    }
                }
                for _ in 0..<10 {
                    if let title = listTitle(), title.frame.minY < window.minY + window.height * 0.35 { break }
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
                        .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)),
                               withVelocity: .slow, thenHoldForDuration: 0.5)
                    pause(1)
                }
                let header = try XCTUnwrap(listTitle(), "\(list): the list's own section title\n\(app.debugDescription)")
                let before = order(app)
                let first = rows.allElementsBoundByIndex
                    .filter { $0.frame.minY >= header.frame.maxY && $0.frame.maxY <= window.minY + window.height * 0.8 }
                    .sorted { $0.frame.minY < $1.frame.minY }
                // No row to lift fails the test (it returned early before, and passed with nothing dragged).
                let from = try XCTUnwrap(first.first, "\(list): a row of the list's own section to lift")
                // Its id now: the element is bound by index, and after the scroll it names whatever row sits there (f56475fc
                // read lb-ws42 after lifting lb-ws16, and failed the UIKit list for a row it never moved).
                let lifted = String(from.identifier.dropFirst("workspace.row.".count))
                mark("autoscroll\(rep)", list, "lift \(from.identifier)")
                // The list's visible bottom edge is the composer's top: a drop over the composer is no drop, and the
                // UIKit list sent the row back from 0.86 of the screen (over the composer at 08fbbd85, with no scroll).
                let composer = app.descendants(matching: .any)["workspaces.inlineComposer.field"]
                let edgeY = composer.exists && composer.frame.minY > window.midY ? composer.frame.minY - 6 : window.minY + window.height * 0.8
                let edge = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: window.midX, dy: edgeY))
                note("CMUX_UI_EDGE autoscroll \(list) y=\(edgeY) composer=\(composer.exists ? composer.frame.minY : -1)")
                let gesture = Self.found[list] ?? Self.found["old"] ?? Self.gestures[0]
                from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .press(forDuration: gesture.hold, thenDragTo: edge, withVelocity: XCUIGestureVelocity(gesture.speed),
                           thenHoldForDuration: 2.5)
                mark("autoscroll\(rep)", list, "dropped")
                note("CMUX_UI_GESTURE autoscroll \(list) \(gesture)")
                note("CMUX_UI_PROBE autoscroll\(rep) \(list) menu=\(menuShows(app))")
                pause(2)
                let after = order(app)
                note("CMUX_UI_PROBE autoscroll\(rep) \(list) scrolled=\(before != after)")
                let above = { (rows: [String]) -> String? in rows.firstIndex(of: lifted).flatMap { $0 > 0 ? rows[$0 - 1] : nil } }
                note("CMUX_UI_PROBE autoscroll\(rep) \(list) landed=\(after.firstIndex(of: lifted) != nil)")
                landed[list] = "\(lifted) under \(above(after) ?? "-")"
                shot(app, "autoscroll\(rep)-\(list)")
                note("CMUX_UI_ORDER autoscroll \(list) before=\(before) after=\(after)")

            }
        }
        _ = landed
    }

    @MainActor func testDragToTheBottomEdgeScrolls() throws {
        // Each list's row neighbour after the drop: the Metal list lands the row where the UIKit list does. For this
        // fixture the UIKit list scrolls under the held row and then sends it back to its slot (b3d61155: lb-ws16 under
        // lb-g0 again), so the test asks for the same end, not for a move.
        var landed: [String: String] = [:]
        for list in Self.lists {
            let app = launch(list, env: ["CMUX_LIST_BENCH": "open", "CMUX_LIST_BENCH_FIXTURES": "n50",
                                         "CMUX_LIST_BENCH_STILL": "top", "CMUX_LIST_BENCH_RENDERER": list])
            defer { app.terminate() }
            // Any type: the UIKit list's cell is a pop-up button to XCUITest.
            let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.lb-'"))
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 60), "\(list): the fixture's rows\n\(app.debugDescription)")
            pause(2)
            // The row comes from the list's own section, under its "Workspaces" title: Needs You and Pinned are other
            // lanes, where a drop at the bottom edge is refused (at 69ac7ef7 the pick lifted a pinned row and the
            // UIKit list rightly sent it back). The list is scrolled up, slowly so it rests, until the title is near
            // the top. On screen by frame, between the bar and the composer: the UIKit list's cells are never
            // `isHittable` to XCUITest (full-list views sit over the collection view), and the press goes to a
            // coordinate anyway.
            let window = app.windows.firstMatch.frame
            let titles = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Workspaces'"))
            let listTitle = { () -> XCUIElement? in
                titles.allElementsBoundByIndex.first {
                    $0.elementType != .button && $0.elementType != .navigationBar
                        && $0.frame.minY > window.minY + 130 && $0.frame.maxY < window.maxY - 120
                }
            }
            for _ in 0..<10 {
                if let title = listTitle(), title.frame.minY < window.minY + window.height * 0.35 { break }
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)),
                           withVelocity: .slow, thenHoldForDuration: 0.5)
                pause(1)
            }
            let header = try XCTUnwrap(listTitle(), "\(list): the list's own section title\n\(app.debugDescription)")
            let before = order(app)
            let first = rows.allElementsBoundByIndex
                .filter { $0.frame.minY >= header.frame.maxY && $0.frame.maxY <= window.minY + window.height * 0.8 }
                .sorted { $0.frame.minY < $1.frame.minY }
            // No row to lift fails the test (it returned early before, and passed with nothing dragged).
            let from = try XCTUnwrap(first.first, "\(list): a row of the list's own section to lift")
            // Its id now: the element is bound by index, and after the scroll it names whatever row sits there (f56475fc
            // read lb-ws42 after lifting lb-ws16, and failed the UIKit list for a row it never moved).
            let lifted = String(from.identifier.dropFirst("workspace.row.".count))
            mark("autoscroll", list, "lift \(from.identifier)")
            // The list's visible bottom edge is the composer's top: a drop over the composer is no drop, and the
            // UIKit list sent the row back from 0.86 of the screen (over the composer at 08fbbd85, with no scroll).
            let composer = app.descendants(matching: .any)["workspaces.inlineComposer.field"]
            let edgeY = composer.exists && composer.frame.minY > window.midY ? composer.frame.minY - 6 : window.minY + window.height * 0.8
            let edge = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: window.midX, dy: edgeY))
            note("CMUX_UI_EDGE autoscroll \(list) y=\(edgeY) composer=\(composer.exists ? composer.frame.minY : -1)")
            let gesture = Self.found[list] ?? Self.found["old"] ?? Self.gestures[0]
            from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: gesture.hold, thenDragTo: edge, withVelocity: XCUIGestureVelocity(gesture.speed),
                       thenHoldForDuration: 2.5)
            mark("autoscroll", list, "dropped")
            note("CMUX_UI_GESTURE autoscroll \(list) \(gesture)")
            XCTAssertFalse(menuShows(app), "\(list): the row menu opened instead of a drag")
            pause(2)
            let after = order(app)
            XCTAssertNotEqual(before, after, "\(list): the list scrolled under the held row")
            let above = { (rows: [String]) -> String? in rows.firstIndex(of: lifted).flatMap { $0 > 0 ? rows[$0 - 1] : nil } }
            XCTAssertNotNil(after.firstIndex(of: lifted), "\(list): the lifted row \(lifted) is on screen where it landed")
            landed[list] = "\(lifted) under \(above(after) ?? "-")"
            shot(app, "autoscroll-\(list)")
            note("CMUX_UI_ORDER autoscroll \(list) before=\(before) after=\(after)")
        }
        XCTAssertEqual(landed["metal"], landed["old"], "the Metal list lands the row where the UIKit list does")
    }

    /// One drag on each list: `from` lifted, moved to `dy` (0 top, 1 bottom) of `to`, held, dropped. Both lists end
    /// in the same order, and not the order they started in.
    @MainActor
    private func drag(_ name: String, from: String, to target: @escaping (XCUIApplication) -> XCUIElement, dy: CGFloat,
                      env: [String: String] = [:], prepare: (@MainActor (XCUIApplication) -> Void)? = nil,
                      cleanup: (@MainActor (XCUIApplication) -> Void)? = nil) {
        var ends: [String: [String]] = [:]
        for list in Self.lists {
            let app = launch(list, env: env)
            defer { app.terminate() }
            let source = row(app, from)
            XCTAssertTrue(source.waitForExistence(timeout: 30), "\(list): \(from)\n\(app.debugDescription)")
            prepare?(app)
            let goal = target(app)
            XCTAssertTrue(goal.waitForExistence(timeout: 10), "\(list): the drop target\n\(app.debugDescription)")
            pause(1.5)
            let before = order(app)
            shot(app, "\(name)-\(list)-before")
            let end = goal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy))
            let start = source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            // Each list searches once, the UIKit list's gesture first; later drags use what each found.
            let first = Self.found["old"].map { [$0] } ?? []
            let tries = Self.found[list].map { [$0] }
                ?? first + Self.gestures.filter { candidate in !first.contains { $0.description == candidate.description } }
            var after = before
            var lifted: Gesture?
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
                note("CMUX_UI_GESTURE \(name) \(list) \(gesture) menu=\(menu) moved=\(after != before)")
                if !menu, after != before {
                    Self.found[list] = gesture
                    lifted = gesture
                    break
                }
            }
            XCTAssertNotNil(lifted, "\(list): no gesture tried lifted a row: \(tries)")
            shot(app, "\(name)-\(list)-after")
            note("CMUX_UI_ORDER \(name) \(list) before=\(before) after=\(after)")
            XCTAssertNotEqual(before, after, "\(list): the drop moved \(from)")
            ends[list] = after
            cleanup?(app)
        }
        XCTAssertEqual(ends["metal"], ends["old"], "\(name): the Metal list ends as the UIKit list does")
        XCTAssertEqual(Self.found["metal"]?.description, Self.found["old"]?.description,
                       "the gesture that lifts a row on the UIKit list lifts it on the Metal list")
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
            // Both lists ask in the same alert (the UIKit list's): its title, the name in a field, Cancel and Rename.
            // The Metal list once renamed in a field over the row, which this refuses.
            let alert = app.alerts["Rename Workspace"]
            XCTAssertTrue(alert.waitForExistence(timeout: 5), "\(list): Rename asks in the alert\n\(app.debugDescription)")
            XCTAssertTrue(alert.textFields.firstMatch.exists, "\(list): the alert's name field")
            XCTAssertEqual(alert.buttons.allElementsBoundByIndex.map(\.label), ["Cancel", "Rename"], "\(list): the alert's buttons")
            XCTAssertFalse(app.textFields["workspaces.rename.field"].exists, "\(list): no field over the row")
            alert.buttons["Cancel"].tap()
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
            if back.waitForExistence(timeout: 5) {
                mark("select", list, "backtap")
                back.tap()
                mark("select", list, "backdone")
            }
            pause(1.5)
            mark("select", list, "back")
        }
    }

    // MARK: Launch drawer

    /// Each list opens with the search drawer as the other does: the mock list is about a screen tall, and the
    /// UICollectionView list starts with Search tucked under the bar. The search ledger's notes (what the tuck did,
    /// the list's content height then) go to the marks.
    @MainActor func testLaunchDrawer() {
        var shown: [String: Bool] = [:]
        for list in Self.lists {
            let app = launch(list, env: ["CMUX_MOBILE_SEARCH_LEDGER": "1"])
            defer { app.terminate() }
            XCTAssertTrue(row(app, "ws-web").waitForExistence(timeout: 30), "\(list): rows\n\(app.debugDescription)")
            pause(1.5)
            let field = app.searchFields.firstMatch
            let bar = app.navigationBars.firstMatch
            // The open drawer's field is in the tree (the bar's frame grows to hold it); a tucked one is not.
            let visible = field.exists && field.frame.height > 20
            shown[list] = visible
            shot(app, "launch-drawer-\(list)")
            let ledger = app.descendants(matching: .any)["search.ledger"]
            let value = ledger.exists ? (ledger.value as? String ?? "") : "none"
            let head = value.components(separatedBy: " trace=").first ?? value
            note("CMUX_UI_DRAWER \(list) shown=\(visible) field=\(field.exists ? "\(field.frame)" : "none") bar=\(bar.frame) \(head)")
        }
        XCTAssertEqual(shown["metal"], shown["old"], "the search drawer at launch: \(shown)")
    }

    // MARK: VoiceOver

    /// What VoiceOver walks on each list, read through the accessibility tree XCUITest reads (the one VoiceOver
    /// reads): each workspace row's identifier and label, top to bottom, the same on both lists.
    @MainActor func testVoiceOverRows() {
        var read: [String: [String]] = [:]
        for list in Self.lists {
            let app = launch(list)
            defer { app.terminate() }
            XCTAssertTrue(row(app, "ws-web").waitForExistence(timeout: 30), "\(list): rows\n\(app.debugDescription)")
            pause(1.0)
            let rows = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row."))
                .allElementsBoundByIndex
            var seen: Set<String> = []
            // The rows on screen: the Metal list also offers VoiceOver its rows off screen (as a collection view
            // reaches them by scrolling; `WorkspacesMetalVoiceOverTreeTests`), which XCUITest lists too.
            let screen = app.frame
            let lines = rows.map { ($0.identifier, $0.label, $0.frame.minY, $0.frame) }
                .filter { $0.3.maxY > screen.minY && $0.3.minY < screen.maxY }
                .sorted { $0.2 < $1.2 }
                .filter { seen.insert($0.0).inserted }
                .map { "\($0.0) | \($0.1)" }
            read[list] = lines
            note("CMUX_UI_VOICEOVER \(list)\n" + lines.joined(separator: "\n"))
        }
        XCTAssertFalse(read["old"]?.isEmpty ?? true, "the UIKit list's rows were read")
        XCTAssertEqual(read["metal"], read["old"], "the rows VoiceOver reads")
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
        // Any type: the UIKit list's cell is a button with a menu (a pop-up button to newer XCUITest).
        app.descendants(matching: .any).matching(identifier: "workspace.row.\(id)").firstMatch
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
        note("CMUX_UI_MARK \(name) \(list) \(step) \(String(format: "%.3f", Date().timeIntervalSince1970))")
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
