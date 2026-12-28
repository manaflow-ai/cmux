import XCTest

/// The parity drags (`WorkspacesMetalParityUITests`) with one finger path replayed into both lists, so the card stands
/// at the same places in both: XCTest's synthesized touch path (`AzizFlings.Kit`), not XCUITest's press-then-drag,
/// whose moves land on each list's frames at different times. The path: a press held until the row lifts, a short move
/// at 400 pt/s that starts the drag (a still finger opens the row's menu instead), then steps of `step` points, each held
/// for `dwell` (five 60 Hz refreshes) so every step's card position settles on screen, then a hold and the drop.
///
/// Each case marks `CMUX_UI_MARK replay-<case> <list> start|end <wall time>`; the path's moves are at fixed offsets
/// from its touch-down (`CMUX_UI_REPLAY` notes them), so the run's video compares the two lists step by step: the gap
/// beside the card, and the refresh that first shows each step.
final class WorkspacesMetalDragReplayUITests: XCTestCase {
    private static let lists = ["old", "metal"]
    /// The lift: the parity suite's hold (its first gesture, which reorders the UIKit list without its menu).
    static let hold: TimeInterval = 0.6
    /// The move that starts the drag, at the parity suite's 400 pt/s.
    static let start: CGFloat = 24
    static let startSpeed: CGFloat = 400
    static let step: CGFloat = 3
    static let dwell: TimeInterval = 5.0 / 60
    nonisolated(unsafe) private var log: [String] = []

    override func setUp() { continueAfterFailure = false }

    override func tearDown() {
        let text = XCTAttachment(string: log.joined(separator: "\n"))
        text.name = "marks-\(name)"
        text.lifetime = .keepAlways
        add(text)
        super.tearDown()
    }

    /// Not compared: the simulator's first drags start their sessions late, and the class's first case paid it (replay
    /// run at 31ac82a1: the UIKit list's session began 785 ms after its lift, against 247 ms in the next case, and the
    /// Metal list's 378 against 255). XCTest runs a class's tests by name, so this one comes first and takes that cost.
    @MainActor func testReplay0WarmsTheDragService() throws {
        try replay("warm-up", from: "ws-web", to: "ws-infra", dy: 0.8)
    }

    @MainActor func testReplayWithinAGroup() throws {
        try replay("within-group", from: "ws-web", to: "ws-infra", dy: 0.8)
    }

    @MainActor func testReplayOutOfAGroup() throws {
        try replay("out-of-group", from: "ws-infra", to: "ws-release", dy: 0.8)
    }

    @MainActor func testReplayWithinPinned() throws {
        try replay("pinned", from: "ws-release", to: "ws-design", dy: 0.8, env: ["CMUX_MOBILE_MOCK_PINNED_PARITY": "1"])
    }

    /// The parity suite's autoscroll: a row of the list's own section carried to the composer's top and held there.
    @MainActor func testReplayToTheBottomEdge() throws {
        for list in Self.lists {
            let app = launch(list, env: ["CMUX_LIST_BENCH": "open", "CMUX_LIST_BENCH_FIXTURES": "n50",
                                         "CMUX_LIST_BENCH_STILL": "top", "CMUX_LIST_BENCH_RENDERER": list])
            defer { app.terminate() }
            let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.lb-'"))
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 60), "\(list): the fixture's rows\n\(app.debugDescription)")
            pause(2)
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
            let from = try XCTUnwrap(rows.allElementsBoundByIndex
                .filter { $0.frame.minY >= header.frame.maxY && $0.frame.maxY <= window.minY + window.height * 0.8 }
                .min { $0.frame.minY < $1.frame.minY }, "\(list): a row of the list's own section to lift")
            let composer = app.descendants(matching: .any)["workspaces.inlineComposer.field"]
            let edgeY = composer.exists && composer.frame.minY > window.midY ? composer.frame.minY - 6 : window.minY + window.height * 0.8
            try play("autoscroll", list, from: CGPoint(x: from.frame.midX, y: from.frame.midY),
                     to: CGPoint(x: window.midX, y: edgeY), endHold: 2.5)
            pause(2)
        }
    }

    // MARK: The path

    @MainActor
    private func replay(_ name: String, from: String, to: String, dy: CGFloat, env: [String: String] = [:]) throws {
        for list in Self.lists {
            let app = launch(list, env: env)
            defer { app.terminate() }
            let source = row(app, from)
            XCTAssertTrue(source.waitForExistence(timeout: 30), "\(list): \(from)\n\(app.debugDescription)")
            let goal = row(app, to)
            XCTAssertTrue(goal.waitForExistence(timeout: 10), "\(list): \(to)\n\(app.debugDescription)")
            pause(1.5)
            let start = CGPoint(x: source.frame.midX, y: source.frame.midY)
            let end = CGPoint(x: goal.frame.midX, y: goal.frame.minY + goal.frame.height * dy)
            try play(name, list, from: start, to: end, endHold: 0.8)
            XCTAssertFalse(menuShows(app), "\(list): the row menu opened instead of a drag")
            pause(2.5)
        }
    }

    /// The offsets (s after the touch-down) of the path's moves from `start` to `end`, with the y each reaches: the
    /// short move at `startSpeed` (a point every 1/120 s), then steps of `step`, `dwell` apart.
    static func path(from start: CGPoint, to end: CGPoint) -> [(offset: Double, y: CGFloat)] {
        let direction: CGFloat = end.y >= start.y ? 1 : -1
        let total = abs(end.y - start.y)
        let lead = min(Self.start, total)
        var moves: [(Double, CGFloat)] = []
        let leadSteps = max(1, Int((Double(lead / startSpeed) * 120).rounded(.up)))
        for index in 1...leadSteps {
            let y = start.y + direction * lead * CGFloat(index) / CGFloat(leadSteps)
            moves.append((hold + Double(lead / startSpeed) * Double(index) / Double(leadSteps), y))
        }
        var at = moves.last?.0 ?? hold
        var travelled = lead
        while travelled < total {
            travelled = min(total, travelled + step)
            at += dwell
            moves.append((at, start.y + direction * travelled))
        }
        return moves
    }

    @MainActor
    private func play(_ name: String, _ list: String, from start: CGPoint, to end: CGPoint, endHold: TimeInterval) throws {
        let kit = try XCTUnwrap(AzizFlings.Kit(), "XCTest's synthesized event records")
        // XCTest reads the app's accessibility tree as it plays a record: cold (the class's first launch), the UIKit
        // list's took 0.6 s on its main thread and its touches came in a burst after the hold (replay run at 47d300c8).
        // Read once now and let the app settle, so the path's touches reach both lists on time.
        _ = XCUIApplication().descendants(matching: .any).count
        pause(1)
        let moves = Self.path(from: start, to: end)
        let record = try XCTUnwrap(kit.record())
        let path = try XCTUnwrap(kit.path(at: start, offset: 0))
        for move in moves { kit.move(path, to: CGPoint(x: start.x, y: move.y), at: move.offset) }
        let last = (moves.last?.offset ?? Self.hold) + endHold
        kit.lift(path, at: last)
        kit.add(path, to: record)
        note("CMUX_UI_REPLAY \(name) \(list) start=\(start.y) end=\(end.y) hold=\(Self.hold) steps=\(moves.count) "
             + "lift=\(last) moves=\(moves.map { String(format: "%.4f:%.1f", $0.offset, $0.y) }.joined(separator: ","))")
        mark("replay-\(name)", list, "start")
        XCTAssertTrue(kit.synthesize(record), "\(list): the path played")
        mark("replay-\(name)", list, "end")
    }

    // MARK: Helpers (as the parity suite's)

    private func note(_ line: String) {
        print(line)
        log.append(line)
    }

    private func mark(_ name: String, _ list: String, _ step: String) {
        note("CMUX_UI_MARK \(name) \(list) \(step) \(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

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
        app.descendants(matching: .any).matching(identifier: "workspace.row.\(id)").firstMatch
    }

    @MainActor
    private func menuShows(_ app: XCUIApplication) -> Bool {
        app.buttons["Close Workspace"].exists || app.buttons["Pin Workspace"].exists || app.buttons["Unpin Workspace"].exists
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

extension AzizFlings.Kit {
    /// The touch lifts at `offset` (the stress suite's strokes lift inside `stroke`).
    func lift(_ path: AnyObject, at offset: Double) {
        unsafeBitCast(liftIMP, to: Offset.self)(path, NSSelectorFromString("liftUpAtOffset:"), offset)
    }
}
