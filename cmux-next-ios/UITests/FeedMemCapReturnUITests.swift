import XCTest

/// MEM-CAP evidence (PR #73376): a Feed of 1,500 events (more than the window holds, the rest on
/// disk), read deep, then back to the top by a status-bar tap and by the "N new" pill. After each
/// landing the chips' place and the first event row are sampled for 3 s: how far the top slid once
/// it had landed, and whether another row took the first place.
/// A measurement, run against the merge base and the head on the same host: it fails only when no
/// way back reaches the top. Prints `MEMCAP-` lines, also attached as the `MEMCAP` text attachment (the run exports no console).
final class FeedMemCapReturnUITests: XCTestCase {
    @MainActor
    func testReturnsToTheTopFromDeepHoldThere() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // 1,500 events: past the head's cap (1,000), and few enough that the base, which holds them all,
        // still answers an accessibility query (3,000 timed out on the base before the first chip).
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "1500"
        // Live events while the reader is deep: the pill counts them.
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_LIVE"] = "2"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"]
        app.launch()

        let all = feedChipsAfterSetup(app)
        let topFrame = settledFrame(all)
        note("MEMCAP-TOP chipsY=\(f(topFrame.minY)) first=\(firstRow(app, below: topFrame.maxY).map { "\($0.id)@\(f($0.y))" } ?? "none")")
        var reached = 0
        for round in 0..<2 {
            deep(app, round: round)
            attach(app, "round\(round)-deep-before-statusbar")
            let path = tapStatusBar(app)
            reached += measure(app, all, top: topFrame, label: "round=\(round) via=statusbar-\(path)") ? 1 : 0
            attach(app, "round\(round)-after-statusbar")

            deep(app, round: round)
            let pill = app.buttons["feed.newPill"]
            if pill.waitForExistence(timeout: 30) {
                attach(app, "round\(round)-deep-before-pill")
                pill.tap()
                reached += measure(app, all, top: topFrame, label: "round=\(round) via=pill") ? 1 : 0
                attach(app, "round\(round)-after-pill")
            } else {
                note("MEMCAP-SLIDE round=\(round) via=pill landed=no-pill")
            }
        }
        // The test's console output is not in the artifact: the `MEMCAP-` lines go in a text attachment too.
        attachNotes()
        XCTAssertGreaterThan(reached, 0, "no way back reached the top")
    }

    /// The chips' frame once two reads 300 ms apart agree (the setup page gone, the first layout done).
    @MainActor private func settledFrame(_ all: XCUIElement) -> CGRect {
        var last = all.frame
        for _ in 0..<40 {
            usleep(300_000)
            let now = all.frame
            if abs(now.minY - last.minY) <= 0.5 { return now }
            last = now
        }
        return last
    }

    /// Far past the window (the head reads it back from disk past `memoryCap`, 1,000 events): swipes
    /// until a visible event is #1,100 or older, at most 200 swipes. Prints the depth reached.
    @MainActor private func deep(_ app: XCUIApplication, round: Int) {
        let t0 = Date()
        var swipes = 0, depth = 0
        while swipes < 200 {
            for _ in 0..<20 { app.swipeUp(velocity: .fast) }
            swipes += 20
            depth = deepestIndex(app)
            if swipes >= 100, depth >= 1100 { break }
        }
        note("MEMCAP-DEEP round=\(round) swipes=\(swipes) deepest=#\(depth)\(depth < 1100 ? " shallow" : "") seconds=\(Int(Date().timeIntervalSince(t0)))")
    }

    /// The largest seeded index among the event rows on screen (`feed.row.stress-N`; live rows,
    /// `stress-live-N`, are skipped).
    @MainActor private func deepestIndex(_ app: XCUIApplication) -> Int {
        eventRows(app, below: -.greatestFiniteMagnitude).compactMap { Int($0.id.dropFirst("feed.row.stress-".count)) }.max() ?? 0
    }

    /// The status bar as a person taps it (the clock, left of the island): UIKit scrolls the list
    /// to the top. Taps once the list is still; if the row on top has not moved in 2 s, the
    /// SpringBoard status bar element. Returns which tap moved it.
    @MainActor private func tapStatusBar(_ app: XCUIApplication) -> String {
        guard let still = stillTopRow(app) else { return "no-row" }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0)).withOffset(CGVector(dx: 0, dy: 14)).tap()
        if moved(app, still) { return "clock" }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let bar = springboard.statusBars.firstMatch
        if bar.exists {
            bar.tap()
            if moved(app, still) { return "springboard" }
        }
        return "none"
    }

    /// The top event row once two reads 200 ms apart agree (the swipes' deceleration over).
    @MainActor private func stillTopRow(_ app: XCUIApplication) -> (id: String, y: CGFloat)? {
        var last = eventRows(app, below: -.greatestFiniteMagnitude).first
        for _ in 0..<50 {
            usleep(200_000)
            let now = eventRows(app, below: -.greatestFiniteMagnitude).first
            if let a = last, let b = now, a.id == b.id, abs(a.y - b.y) <= 0.5 { return b }
            last = now
        }
        return last
    }

    /// Whether the row that was on top moved or left within 2 s.
    @MainActor private func moved(_ app: XCUIApplication, _ still: (id: String, y: CGFloat)) -> Bool {
        let cell = app.cells[still.id]
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 2 {
            // A real scroll toward the top: the row leaves or goes down by a screen's worth (a live
            // row's height change above it moves it a little, and is no answer to the tap).
            if !cell.exists || cell.frame.minY - still.y > 300 { return true }
            usleep(100_000)
        }
        return false
    }

    /// The event rows on screen whose bottom is below `top`, top first: identifier and top.
    @MainActor private func eventRows(_ app: XCUIApplication, below top: CGFloat) -> [(id: String, y: CGFloat)] {
        read(app).rows.filter { $0.bottom > top + 1 }.map { (id: $0.id, y: $0.y) }
    }

    /// One snapshot of the list (one accessibility query, not one per cell): the "All" chip's top
    /// and the event rows on screen, top first.
    @MainActor private func read(_ app: XCUIApplication) -> (chipsY: CGFloat?, rows: [(id: String, y: CGFloat, bottom: CGFloat)]) {
        guard let snap = try? app.tables["feed.list"].snapshot() else { return (nil, []) }
        var chips: CGFloat?
        var rows: [(id: String, y: CGFloat, bottom: CGFloat)] = []
        var stack: [XCUIElementSnapshot] = [snap]
        while let node = stack.popLast() {
            if node.elementType == .cell, node.identifier.hasPrefix("feed.row."), node.frame.height > 1 {
                rows.append((id: node.identifier, y: node.frame.minY, bottom: node.frame.maxY))
                continue
            }
            if chips == nil, node.elementType == .button, node.label == "All" { chips = node.frame.minY }
            stack.append(contentsOf: node.children)
        }
        return (chips, rows.sorted { $0.y < $1.y })
    }

    /// The first event row under the chips (seeded or live): its id and top.
    @MainActor private func firstRow(_ app: XCUIApplication, below chipsBottom: CGFloat) -> (id: String, y: CGFloat)? {
        eventRows(app, below: chipsBottom).first.map { (id: String($0.id.dropFirst("feed.row.".count)), y: $0.y) }
    }

    /// Waits up to 60 s for the chips at their launch place, then samples the chips and the first
    /// row for 3 s, time-stamped. Prints the landing time, the largest distance from the launch
    /// place after landing, and whether the first row changed.
    @MainActor private func measure(_ app: XCUIApplication, _ all: XCUIElement, top: CGRect, label: String) -> Bool {
        let t0 = Date()
        var landedAt: TimeInterval?
        var path: [String] = []
        while Date().timeIntervalSince(t0) < 60 {
            let frame = all.exists ? all.frame : nil
            if let frame, path.count < 40 { path.append("\(String(format: "%.1f", Date().timeIntervalSince(t0))):\(f(frame.minY - top.minY))") }
            if let frame, abs(frame.minY - top.minY) < 1 {
                landedAt = Date().timeIntervalSince(t0)
                break
            }
            usleep(100_000)
        }
        guard let landedAt else {
            let y = all.exists ? f(all.frame.minY - top.minY) : "gone"
            note("MEMCAP-SLIDE \(label) landed=no offTop=\(y) path=[\(path.suffix(12).joined(separator: ","))]")
            return false
        }
        let landedRow = firstRow(app, below: top.maxY)
        // A live event arriving at the top takes the first place (base and head alike): only a
        // first row that is not a newer live arrival counts as the first place changing.
        func liveTick(_ id: String) -> Int? { id.hasPrefix("stress-live-") ? Int(id.dropFirst("stress-live-".count)) : nil }
        var newestLive = landedRow.flatMap { liveTick($0.id) } ?? -1
        var lastFirst = landedRow?.id
        var displaced = 0, arrivals = 0
        var samples: [String] = []
        var worst: CGFloat = 0
        let s0 = Date()
        while Date().timeIntervalSince(s0) < 3 {
            let at = String(format: "%.2f", Date().timeIntervalSince(s0))
            let now = read(app)
            if let chipsY = now.chipsY ?? (all.exists ? all.frame.minY : nil) {
                let dy = chipsY - top.minY
                worst = max(worst, abs(dy))
                let row = now.rows.first { $0.bottom > top.maxY + 1 }
                let id = row.map { String($0.id.dropFirst("feed.row.".count)) }
                if let id, id != lastFirst {
                    if let k = liveTick(id), k > newestLive { newestLive = k; arrivals += 1 } else { displaced += 1 }
                    lastFirst = id
                }
                samples.append("\(at):\(f(dy))/\(id ?? "-")@\(row.map { f($0.y) } ?? "-")")
            } else {
                worst = .infinity
                samples.append("\(at):gone")
            }
            usleep(50_000)
        }
        let first = landedRow.map { "\($0.id)@\(f($0.y))" } ?? "none"
        note("MEMCAP-SLIDE \(label) landed=\(String(format: "%.1f", landedAt))s maxSlide=\(worst.isFinite ? f(worst) : "gone")pt firstRow=\(first) firstRowDisplaced=\(displaced) liveArrivals=\(arrivals) n=\(samples.count) samples=[\(samples.joined(separator: " "))]")
        return true
    }

    private var notes: [String] = []

    private func note(_ line: String) {
        print(line)
        notes.append(line)
    }

    private func attachNotes() {
        let text = XCTAttachment(string: notes.joined(separator: "\n"))
        text.name = "MEMCAP"
        text.lifetime = .keepAlways
        add(text)
    }

    private func f(_ value: CGFloat) -> String { String(format: "%.1f", value) }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
