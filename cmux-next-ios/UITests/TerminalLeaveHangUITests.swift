import XCTest

/// Leaving a terminal page holds the main thread no longer than a frame or two. The page's card is
/// taken as it leaves (`TerminalViewController.viewWillDisappear`); its render on the main thread
/// (CIContext building its pipeline, then a blank-frame scan) held it 739 ms on the improvement
/// loop's tour (2026-12-04). The app's ping log (`CMUX_MOBILE_PING_LOG`) logs every main-queue
/// ping answered 50 ms or more late, and the page logs what its leave spent on the card
/// (`TerminalLeaveTiming`). The test leaves the zsh page two ways (back to the list, into the tab
/// grid), five times each, and reads the longest hang inside each leave's window.
final class TerminalLeaveHangUITests: XCTestCase {
    private let hangLog = "/tmp/cmux-hang-\(UUID().uuidString).jsonl"

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: hangLog)
    }

    @MainActor
    func testLeavingATerminalDoesNotHang() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_PING_LOG"] = hangLog
        app.launchEnvironment["CMUX_MOBILE_PING_MS"] = "50"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the zsh page\n\(app.debugDescription)")
        // The mock session's intro streams in; the page has drawn rows before it leaves.
        pause(4)
        shot(app, "terminal-open")

        var worst: [String: Int] = [:]
        for round in 1...5 {
            // Back to the Workspaces list, then into the workspace again (the zsh tab is restored).
            let (backMs, _) = leave("back-\(round)") {
                let workspaces = app.buttons["Workspaces"].firstMatch
                let back = app.buttons.matching(NSPredicate(format: "label ==[c] 'Back'")).firstMatch
                if workspaces.exists, workspaces.isHittable { workspaces.tap() } else if back.exists, back.isHittable { back.tap() } else { edgeSwipe(app) }
            }
            worst["back", default: 0] = max(worst["back", default: 0], backMs)
            if round == 1 { shot(app, "left-to-list") }
            let row = app.buttons.matching(identifier: "workspace.row.ws-cmux").firstMatch
            if row.waitForExistence(timeout: 5) { row.tap() }
            // The workspace opens on the tab it shows first; the zsh tab from the grid when that is
            // another one.
            if !field.waitForExistence(timeout: 5) { openZsh(app) }
            XCTAssertTrue(field.waitForExistence(timeout: 10), "round \(round): the zsh page again")
            pause(1.5)

            // Into the tab grid, then back to the zsh page.
            let (gridMs, _) = leave("grid-\(round)") {
                let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
                if tabs.exists { tabs.tap() }
            }
            worst["grid", default: 0] = max(worst["grid", default: 0], gridMs)
            if round == 1 { shot(app, "left-to-grid") }
            openZsh(app, fromGrid: true)
            XCTAssertTrue(field.waitForExistence(timeout: 10), "round \(round): back on the zsh page")
            pause(1.5)
        }
        let all = hangs(), own = leaves()
        let ownMax = own.map(\.ms).max() ?? -1
        print("CMUX_LEAVE_HANG worst back=\(worst["back"] ?? 0) grid=\(worst["grid"] ?? 0) ms; card work max=\(ownMax) ms of \(own.map(\.ms)); every hang \(all.map(\.ms))")
        let note = XCTAttachment(string: "worst hang back=\(worst["back"] ?? 0) ms, grid=\(worst["grid"] ?? 0) ms\n"
                                 + "viewWillDisappear card work: \(own.map(\.ms)) ms (max \(ownMax))\n"
                                 + all.map { "\(String(format: "%.3f", $0.t)) \($0.ms) ms" }.joined(separator: "\n"))
        note.name = "leave-hangs"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertFalse(own.isEmpty, "the page logged its leaves (DEBUG TerminalLeaveTiming)")
        XCTAssertLessThan(ownMax, 16, "the card's work on the main thread as the page leaves: \(own.map(\.ms)) ms")
        // The windows' longest hangs are reported only: they hold the list's and the grid's own
        // first layout too, the same before and after the card left the main thread (fleet runs,
        // 2026-12-04: 179 and 189 ms back to the list), so they do not measure the card.
    }

    // MARK: Helpers

    /// Runs `action` and returns the longest main-thread hang the meter logged from just before it
    /// to 1.5 s after (the page's leave and its card's render), and how many.
    @MainActor
    private func leave(_ label: String, _ action: () -> Void) -> (Int, Int) {
        let start = Date().timeIntervalSince1970
        action()
        pause(1.5)
        let end = Date().timeIntervalSince1970
        // A hang is logged when it ends: one that began in the window ends by its end plus its length.
        let inside = hangs().filter { $0.t >= start && $0.t <= end + 1 }
        let ms = inside.map(\.ms).max() ?? 0
        print("CMUX_LEAVE_HANG \(label) max=\(ms) ms hangs=\(inside.map(\.ms))")
        return (ms, inside.count)
    }

    /// The meter's hangs (`ms`): main-queue pings answered 50 ms or more late.
    private func hangs() -> [(t: Double, ms: Int)] { rows("ms") }

    /// The page's own leave work (`leave_ms`): what `viewWillDisappear` spent on the card.
    private func leaves() -> [(t: Double, ms: Int)] { rows("leave_ms") }

    private func rows(_ key: String) -> [(t: Double, ms: Int)] {
        guard let text = try? String(contentsOfFile: hangLog, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let t = row["t"] as? Double, let ms = row[key] as? Double else { return nil }
            return (t, Int(ms.rounded()))
        }
    }

    /// The zsh tab, from the tab grid (opened first unless `fromGrid`).
    @MainActor
    private func openZsh(_ app: XCUIApplication, fromGrid: Bool = false) {
        if !fromGrid {
            let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
            if tabs.waitForExistence(timeout: 5) { tabs.tap() }
            pause(1.0)
        }
        // The grid's card ("zsh, tab"); a bare "zsh" is the strip's chip, hidden under the grid.
        let card = app.buttons.matching(NSPredicate(format: "label ==[c] 'zsh, tab'")).firstMatch
        if card.waitForExistence(timeout: 5) { card.tap() }
    }

    /// An interactive back swipe from the left edge.
    @MainActor
    private func edgeSwipe(_ app: XCUIApplication) {
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)),
                   withVelocity: 400, thenHoldForDuration: 0.05)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "leave-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
