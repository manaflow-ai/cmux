import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Leo (ask-3fda3b3a7e, softened): "opening a new tab in a pane with many tabs ... the animations are weird". In an
/// overflowing strip scrolled to its end, Cmd-T appends a tab and selects it: the strip scrolls one tab left to show it
/// while it grows in at the end. The tabs already on screen move once, left, on one curve: never right then back, never
/// a step from one frame to the next.
///
/// Read per 120 Hz tick from the cells' layers (`MotionPath`, the render server's own evaluation of every move on a
/// layer, the scroll part included), from the strip before the open to well after every move ends. No window.
@MainActor @Suite(.serialized) struct TabStripOverflowOpenMotionTests {
    enum Turn: String, CaseIterable, CustomTestStringConvertible {
        /// The new tab is added and selected in one model change (Cmd-T).
        case sameTurn
        /// The new tab is added, then selected in a later model change (a script's `new-tab` then `select-tab`).
        case nextTurn

        var testDescription: String { rawValue }
    }

    static let tick: CFTimeInterval = 1.0 / 120

    /// Every tab's left edge in the strip's view (its layer's position plus every move on it) at `time`.
    static func shownX(_ strip: TabStripView, _ ids: [TabID], at time: CFTimeInterval) -> [TabID: CGFloat] {
        var xs: [TabID: CGFloat] = [:]
        for id in ids {
            guard let cell = strip.cells[id] else { continue }
            xs[id] = TabCloseMotionTests.shown(cell, at: time).x
        }
        return xs
    }

    @Test(arguments: Turn.allCases)
    func theTabsOnScreenSlideLeftOnceWhenANewTabOpensAtTheEnd(_ turn: Turn) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let count = 30
            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(count), selected: TabID("tab\(count - 1)"))
            let strip = rig.strip
            rig.pane.setFrameSize(NSSize(width: 480, height: 300))
            rig.pane.layoutSubtreeIfNeeded()
            try #require(strip.result.isOverflowing, "SETUP: the strip is not crowded")
            strip.reveal(TabID("tab\(count - 1)"), animated: false)
            let end = TabScrollMath.clamp(.greatestFiniteMagnitude, contentWidth: strip.result.contentWidth, viewportWidth: strip.viewportWidth)
            try #require(abs(strip.scrollOffset - end) < 0.5, "SETUP: the strip is at \(strip.scrollOffset), not its end \(end)")

            let old = (0..<count).map { TabID("tab\($0)") }
            let start = CACurrentMediaTime()
            let before = Self.shownX(strip, old, at: start)
            let id = TabID("new")
            rig.model.tabs.append(TabItem(id: id, title: "New Tab"))
            switch turn {
            case .sameTurn:
                rig.model.selectedID = id
                strip.sync(fromModel: true)
            case .nextTurn:
                strip.syncFromModel()
                rig.model.selectedID = id
                strip.syncFromModel()
            }
            try #require(strip.cells[id] != nil, "the new tab has no cell")
            let begin = try #require(TabCloseMotionTests.moveBegin(Array(strip.cells.values)), "the open started no move")

            // The tabs in view before the open (at least partly): the ones a person watches.
            let viewport = strip.viewportWidth
            let watched = old.filter { tab in
                guard let x = before[tab], let width = strip.result.slot(tab)?.width else { return false }
                return x + width > 0 && x < viewport
            }
            try #require(watched.count >= 3, "SETUP: only \(watched.count) tabs in view")

            var series: [TabID: [CGFloat]] = Dictionary(uniqueKeysWithValues: watched.map { ($0, [before[$0] ?? 0]) })
            var time = begin
            while time <= begin + 1.2 {
                let xs = Self.shownX(strip, watched, at: time)
                for tab in watched { series[tab]?.append(xs[tab] ?? .nan) }
                time += Self.tick
            }

            var failures: [String] = []
            for tab in watched {
                let xs = series[tab] ?? []
                guard let first = xs.first, let last = xs.last else { continue }
                let travel = last - first
                // One direction: no tick moves against the overall travel by more than half a point.
                let reversals = zip(xs, xs.dropFirst()).enumerated().filter { _, pair in
                    let step = pair.1 - pair.0
                    return abs(travel) > 0.5 ? step * travel.sign.rawSign < -0.5 : abs(step) > 0.5
                }
                if let (index, pair) = reversals.first {
                    failures.append("\(tab.rawValue) reversed at tick \(index): \(pair.0) -> \(pair.1) (travel \(travel))")
                }
                // A slide: no single tick jumps more than a few points (the tween's fastest tick, at 120 Hz, is far below).
                if let (index, pair) = zip(xs, xs.dropFirst()).enumerated().first(where: { abs($0.1.1 - $0.1.0) > 12 }) {
                    failures.append("\(tab.rawValue) stepped \(pair.1 - pair.0) pt at tick \(index): \(pair.0) -> \(pair.1)")
                }
                // Left, once: the scroll that shows the new tab moves the tabs left (or not at all).
                if travel > 0.5 { failures.append("\(tab.rawValue) ended \(travel) pt right of where it was") }
            }
            let sample = watched.prefix(3).map { tab in
                "\(tab.rawValue): " + (series[tab] ?? []).prefix(40).map { String(format: "%.1f", $0) }.joined(separator: " ")
            }.joined(separator: "\n")
            #expect(failures.isEmpty, "\(turn): \(failures.prefix(8).joined(separator: "; "))\n\(sample)")
            // The new tab ends in view at the strip's end.
            let shown = try #require(strip.cells[id].map { TabCloseMotionTests.shown($0, at: begin + 2) })
            #expect(shown.x + shown.width <= viewport + 0.5 && shown.x >= 0, "the new tab rests at \(shown), outside the viewport \(viewport)")
        }
    }

    /// The filmstrips' "step and reversal" (the third tab's x 140 -> 185 -> 152 -> 140 on Cmd-T): the pointer rests on a
    /// tab, and the hover highlight jumped at the open's first frame to the tab whose resting place is under the pointer,
    /// a slot right of it while it still slid, then slid back with it. The highlight stays on the tab drawn under the
    /// pointer, so the highlighted tab moves once, left, on the open's curve.
    @Test(arguments: Turn.allCases)
    func theHoverHighlightUnderAStillPointerSlidesWithItsTab(_ turn: Turn) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let count = 30
            let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(count), selected: TabID("tab\(count - 1)"))
            let strip = rig.strip
            rig.pane.setFrameSize(NSSize(width: 480, height: 300))
            rig.pane.layoutSubtreeIfNeeded()
            try #require(strip.result.isOverflowing, "SETUP: the strip is not crowded")
            strip.reveal(TabID("tab\(count - 1)"), animated: false)

            // The pointer rests near the right end of the third tab in view (the recording's rig: on its close button).
            let inView = (0..<count).map { TabID("tab\($0)") }.filter { id in
                guard let frame = strip.cells[id]?.frame else { return false }
                return frame.minX >= 0 && frame.maxX <= strip.viewportWidth
            }
            try #require(inView.count >= 4, "SETUP: only \(inView.count) tabs in view")
            let under = inView[2]
            let rest = try #require(strip.cells[under]?.frame)
            let point = strip.convert(CGPoint(x: rest.maxX - 6, y: rest.midY), from: strip.tabsClip)
            strip.updateHover(at: point, moved: false)
            try #require(strip.hoveredID == under, "SETUP: the pointer hovers \(strip.hoveredID?.rawValue ?? "nothing"), not \(under.rawValue)")
            let highlightedBefore = TabCloseMotionTests.shown(try #require(strip.cells[under]), at: CACurrentMediaTime()).x

            let id = TabID("new")
            rig.model.tabs.append(TabItem(id: id, title: "New Tab"))
            switch turn {
            case .sameTurn:
                rig.model.selectedID = id
                strip.sync(fromModel: true)
            case .nextTurn:
                strip.syncFromModel()
                strip.updateHover(at: point, moved: false)
                rig.model.selectedID = id
                strip.syncFromModel()
            }
            // What the strip's frame pass does after every change (`geometryDidChange`, which needs a window).
            strip.updateHover(at: point, moved: false)
            let begin = try #require(TabCloseMotionTests.moveBegin(Array(strip.cells.values)), "the open started no move")
            let hovered = try #require(strip.hoveredID, "the open left no tab hovered under the still pointer")
            let cell = try #require(strip.cells[hovered])

            // The highlight's x, frame by frame (120 Hz), from the frame before the open.
            var xs: [CGFloat] = [highlightedBefore]
            var time = begin
            while time <= begin + 1.2 {
                xs.append(TabCloseMotionTests.shown(cell, at: time).x)
                time += Self.tick
            }
            let steps = zip(xs, xs.dropFirst()).map { $0.1 - $0.0 }
            let rightward = steps.filter { $0 > 0.5 }
            let biggest = steps.map(abs).max() ?? 0
            let trace = xs.prefix(30).map { String(format: "%.1f", $0) }.joined(separator: " ")
            #expect(hovered == under, "\(turn): the highlight moved from \(under.rawValue) to \(hovered.rawValue) under a still pointer")
            #expect(rightward.isEmpty, "\(turn): the highlight moved right by \(rightward) pt: \(trace)")
            #expect(biggest <= 12, "\(turn): the highlight stepped \(biggest) pt in one frame: \(trace)")
        }
    }
}

private extension FloatingPointSign {
    var rawSign: CGFloat { self == .minus ? -1 : 1 }
}
