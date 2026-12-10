import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A strip move is one 200 ms curve, whatever else the strip hears meanwhile.
///
/// On the base app (frame traces of its Release build, 2026-12-07) a sync that moved no tab restarted the moves in
/// flight from where they showed. The daemon's echo of a new tab (its title, its icon, its own id) lands 30 to 150 ms
/// into the tab's open, so an open or a reopen ran as two ease-outs, 250 to 350 ms; six New Tab keys ended 300 ms
/// after the last. Chrome leaves a view that already heads to its target alone (`BoundsAnimator::AnimateViewTo`).
///
/// The seam is `TabCloseMotionTests`': the strip in no window, every tick read from the layers' animations as the
/// render server evaluates them. Time passes by making every animation older (`TabCloseLikeChromeTests.age`).
@MainActor @Suite(.serialized) struct TabStripEchoSyncTests {
    enum Act: String, CaseIterable, CustomTestStringConvertible {
        case open, close, reopen

        var testDescription: String { rawValue }
    }

    /// A strip with `act` just begun, and the seconds its move takes.
    static func begun(_ act: Act) throws -> (run: TabStripBurstTests.Run, duration: CFTimeInterval) {
        var run = TabStripBurstTests.Run(tabs: 5)
        if act == .reopen {
            // The close it undoes is over: with no motion the tab goes at once.
            Motion.reduceMotionOverride = true
            try run.close()
            Motion.reduceMotionOverride = false
        }
        try #require(TabCloseMotionTests.moveKeys(run.strip).isEmpty, "SETUP: a strip move runs before the \(act.rawValue)")
        switch act {
        case .open: run.open()
        case .close: try run.close()
        case .reopen: try run.reopen()
        }
        let token: MotionTween = act == .close ? .tabClose : .tabOpen
        return (run, Motion.tabs.duration(token, in: nil))
    }

    /// The keys of the strip moves on each tab's layer and on the +, by name.
    static func moveKeys(_ strip: TabStripView) -> [String: [String]] {
        var keys: [String: [String]] = [:]
        func own(_ layer: CALayer?) -> [String] { (layer?.animationKeys() ?? []).filter { $0.hasPrefix(TabStripMove.keyPrefix) }.sorted() }
        for (id, cell) in strip.cells where !own(cell.layer).isEmpty { keys[id.rawValue] = own(cell.layer) }
        if !own(strip.newTabButton.layer).isEmpty { keys["+"] = own(strip.newTabButton.layer) }
        return keys
    }

    /// Where every tab and the + show on each 120 Hz tick of `seconds` from `begin`: `[name: [x, width]]` per tick.
    static func path(_ strip: TabStripView, from begin: CFTimeInterval, for seconds: CFTimeInterval) -> [[String: [CGFloat]]] {
        (0...Int((seconds * 120).rounded(.up)) + 2).map { tick in
            let time = begin + Double(tick) / 120
            var row: [String: [CGFloat]] = [:]
            for (id, cell) in strip.cells {
                let shown = TabCloseMotionTests.shown(cell, at: time)
                row[id.rawValue] = [shown.x, shown.width]
            }
            if let plus = strip.newTabButton.layer { row["+"] = [TabCloseLikeChromeTests.shownX(plus, at: time), 0] }
            return row
        }
    }

    /// The ticks where `other` differs from `path` by more than half a point, as lines for a failure.
    static func differences(_ path: [[String: [CGFloat]]], _ other: [[String: [CGFloat]]]) -> [String] {
        var lines: [String] = []
        for (tick, (was, now)) in zip(path, other).enumerated() {
            for (name, values) in was.sorted(by: { $0.key < $1.key }) {
                guard let shows = now[name] else { lines.append("tick \(tick): \(name) is gone"); continue }
                if zip(values, shows).contains(where: { abs($0 - $1) > 0.5 }) { lines.append("tick \(tick): \(name) shows \(shows), alone it showed \(values)") }
            }
        }
        return lines
    }

    /// One, three and ten syncs that move no tab land during an open, a close and a reopen (a title each, as the
    /// daemon's echo brings it): the move keeps its animations, and every tick of it shows what it shows with no echo.
    @Test(arguments: Act.allCases, [1, 3, 10])
    func aSyncThatMovesNoTabLeavesAMoveInFlightAlone(_ act: Act, echoes: Int) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let (run, duration) = try Self.begun(act)
            let strip = run.strip
            let begin = try #require(TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)), "SETUP: the \(act.rawValue) began no move")
            let keys = Self.moveKeys(strip)
            let alone = Self.path(strip, from: begin, for: duration)
            // The echoes land through the first three quarters of the move.
            let step = duration * 0.75 / Double(echoes)
            for echo in 1...echoes {
                let aged = TabCloseLikeChromeTests.age(strip, by: step)
                try #require(aged > 0, "SETUP: no animation of the strip aged, so echo \(echo) lands at the move's begin")
                let selected = run.rig.model.selectedID
                let found = run.rig.model.tabs.firstIndex { $0.id == selected }
                let index = try #require(found, "SETUP: no selected tab")
                run.rig.model.tabs[index].title = "echo \(echo) of \(echoes)"
                run.sync()
            }
            let after = Self.moveKeys(strip)
            #expect(after == keys, "\(echoes) syncs that moved no tab changed the moves of a \(act.rawValue): \(keys) became \(after)")
            // The echoed move is read from the begin its layers hold now. `age` took the echoes' time off that begin one
            // step at a time, and `begin - step * echoes` is not that sum to the last bit: read one bit before the
            // move's begin, tick 0 shows a move that has not begun, every tab at rest.
            let expected = begin - step * Double(echoes)
            let echoedBegin = try #require(TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)), "SETUP: no move is left on the strip after the echoes")
            #expect(abs(echoedBegin - expected) < 0.000_001, "\(echoes) syncs that moved no tab began the move of a \(act.rawValue) again, \(echoedBegin - expected) s after its begin")
            let echoed = Self.path(strip, from: echoedBegin, for: duration)
            let differences = Self.differences(alone, echoed)
            #expect(differences.isEmpty, Comment(rawValue: "a \(act.rawValue) with \(echoes) echoes: \(differences.count) ticks differ\n" + differences.prefix(12).joined(separator: "\n")))
            // It ends when it would have: at rest one tick past its duration, every tab at its model frame.
            let end = echoedBegin + duration + 1.0 / 120
            for (id, cell) in strip.cells where !strip.dying.contains(id) {
                let shown = TabCloseMotionTests.shown(cell, at: end)
                #expect(abs(shown.x - cell.layer.frame.minX) < 0.5 && abs(shown.width - cell.layer.frame.width) < 0.5,
                        "\(id.rawValue) still moves \(Int(duration * 1000)) ms after the \(act.rawValue) began: \(shown), at rest \(cell.layer.frame)")
            }
        }
    }

    /// The daemon's tab taking its stand-in's cell is such a sync too: the cell keeps the moves it had.
    @Test func aStandInsSwapLeavesItsOpenAlone() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let (run, duration) = try Self.begun(.open)
            let strip = run.strip
            let begin = try #require(TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)), "SETUP: the open began no move")
            let standIn = try #require(run.rig.model.tabs.last)
            let tab = TabItem(id: TabID("daemon-\(standIn.id.rawValue)"), title: standIn.title)
            @MainActor func renamed(_ rows: [[String: [CGFloat]]]) -> [[String: [CGFloat]]] {
                var named: [[String: [CGFloat]]] = []
                for var row in rows {
                    if let values = row.removeValue(forKey: standIn.id.rawValue) { row[tab.id.rawValue] = values }
                    named.append(row)
                }
                return named
            }
            let alone = renamed(Self.path(strip, from: begin, for: duration))
            let keys = Self.moveKeys(strip)[standIn.id.rawValue] ?? []
            let aged = TabCloseLikeChromeTests.age(strip, by: 0.09)
            try #require(aged > 0, "SETUP: no animation of the strip aged, so the swap lands at the open's begin")
            run.rig.model.successors[tab.id] = standIn.id
            run.rig.model.tabs = Array(run.rig.model.tabs.dropLast()) + [tab]
            run.rig.model.selectedID = tab.id
            run.sync()
            let after = Self.moveKeys(strip)[tab.id.rawValue] ?? []
            #expect(after == keys, "the swap changed the moves of the opening tab: \(keys) became \(after)")
            let differences = Self.differences(alone, Self.path(strip, from: begin - 0.09, for: duration))
            #expect(differences.isEmpty, Comment(rawValue: "an open whose stand-in is swapped 90 ms in: \(differences.count) ticks differ\n" + differences.prefix(12).joined(separator: "\n")))
        }
    }
}
