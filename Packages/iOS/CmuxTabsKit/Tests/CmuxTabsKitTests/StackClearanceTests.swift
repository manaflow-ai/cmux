#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif
import Testing
@testable import CmuxTabsKit

/// Pane stacks next to pane stacks never touch (Aziz, 2026-12-02: "all 4 adjacent tab panes 2+
/// tab panes" — he suspected the stacks' containers overlap). Every pane holds two or more tabs,
/// so every card in the grid is a stack; on every iPhone size, portrait and landscape, and two,
/// three and four columns, no stack's glass (rows, bridges and rim) or count badge may come
/// within `minimum` of another stack's: folded, with one or two open, at every sampled moment of
/// a stack opening or folding (`StackMorph`), and through the zoom between a page and the grid.
/// Each case prints a `CLEARANCE` line with its smallest gap for the report.
struct StackClearanceTests {
    /// Clear background between two stacks' glass, rims included, in points.
    static let minimum: CGFloat = 3

    struct Screen: CustomStringConvertible, Sendable {
        var name: String
        var size: CGSize
        var safeTop: CGFloat
        var safeBottom: CGFloat
        var columns: Int
        var description: String { name }
    }

    static let screens: [Screen] = [
        Screen(name: "SE 375x667", size: CGSize(width: 375, height: 667), safeTop: 20, safeBottom: 0, columns: 2),
        Screen(name: "17 Pro 402x874", size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, columns: 2),
        Screen(name: "17 Pro Max 440x956", size: CGSize(width: 440, height: 956), safeTop: 62, safeBottom: 34, columns: 2),
        Screen(name: "SE landscape 667x375", size: CGSize(width: 667, height: 375), safeTop: 0, safeBottom: 0, columns: 2),
        Screen(name: "17 Pro landscape 874x402", size: CGSize(width: 874, height: 402), safeTop: 0, safeBottom: 21, columns: 2),
        Screen(name: "17 Pro Max landscape 956x440", size: CGSize(width: 956, height: 440), safeTop: 0, safeBottom: 21, columns: 2),
        Screen(name: "3 columns 667", size: CGSize(width: 667, height: 375), safeTop: 0, safeBottom: 0, columns: 3),
        Screen(name: "4 columns 874", size: CGSize(width: 874, height: 402), safeTop: 0, safeBottom: 21, columns: 4),
        Screen(name: "4 columns 956", size: CGSize(width: 956, height: 440), safeTop: 0, safeBottom: 21, columns: 4),
    ]

    /// Tabs per pane, every pane a stack.
    static let workspaces: [(name: String, panes: [Int])] = [
        ("2 panes", [2, 3]),
        ("3 panes", [2, 3, 2]),
        ("4 panes", [2, 3, 2, 4]),
        ("6 panes", [2, 3, 2, 4, 2, 3]),
        ("8 panes", [2, 3, 2, 4, 2, 3, 2, 4]),
        ("8 panes of 2", [2, 2, 2, 2, 2, 2, 2, 2]),
        ("mixed 2 9 2 120 3 12", [2, 9, 2, 120, 3, 12]),
    ]

    struct Workspace {
        var ids: [String] = []
        var paneOf: [String: Int] = [:]
        var stackIDs: [String] = []

        init(_ panes: [Int]) {
            for (p, n) in panes.enumerated() {
                stackIDs.append("p\(p)")
                for i in 0..<n {
                    ids.append("p\(p)-\(i)")
                    paneOf["p\(p)-\(i)"] = p
                }
            }
        }

        func stack(_ id: String) -> TabsKitStack? {
            paneOf[id].map { TabsKitStack(id: "p\($0)", title: "Pane \($0 + 1)", frontTabID: "p\($0)-0") }
        }

        func plan(open: Set<String>) -> TabStackPlan {
            TabStackPlan(ids: ids, stack: { self.stack($0) }, active: nil, open: open)
        }
    }

    static func layout(_ s: Screen, _ plan: TabStackPlan) -> OverviewLayout {
        OverviewLayout(size: s.size, safeTop: s.safeTop, safeBottom: s.safeBottom, count: plan.visible.count, columns: s.columns)
    }

    static func atRest(_ s: Screen, _ plan: TabStackPlan) -> [StackMorph.Container] {
        let l = layout(s, plan)
        return StackMorph.containers(before: plan, beforeLayout: l, after: plan, afterLayout: l, stack: "", t: 1)
    }

    static func report(_ s: Screen, _ w: String, _ kind: String, _ value: CGFloat, _ at: String) {
        print("CLEARANCE | \(s.name) | \(w) | \(kind) | \(String(format: "%.2f", Double(value))) | \(at)")
    }

    /// Folded, each stack open by itself, and the first two open beside folded neighbours.
    @Test(arguments: screens)
    func atRestNoStackTouchesAnother(_ s: Screen) {
        for (name, panes) in Self.workspaces {
            let w = Workspace(panes)
            var opens: [Set<String>] = [[]]
            opens += w.stackIDs.map { [$0] }
            opens.append(Set(w.stackIDs.prefix(2)))
            var worst: (CGFloat, String) = (.infinity, "")
            for open in opens {
                guard let m = StackMorph.minClearance(Self.atRest(s, w.plan(open: open))) else { continue }
                if m.value < worst.0 { worst = (m.value, "open \(open.sorted()) \(m.between.0)/\(m.between.1)") }
            }
            Self.report(s, name, "rest", worst.0, worst.1)
            #expect(worst.0 >= Self.minimum, "\(s.name), \(name) at rest: \(worst.1) are \(worst.0) pt apart")
        }
    }

    /// Every stack opening and folding, with every other stack folded and with the first stack
    /// already open next to it, sampled from start to rest.
    @Test(arguments: screens)
    func openingAndFoldingNeverTouchANeighbour(_ s: Screen) {
        for (name, panes) in Self.workspaces {
            let w = Workspace(panes)
            var worst: (CGFloat, String) = (.infinity, "")
            for start in [Set<String>(), [w.stackIDs[0]]] {
                for id in w.stackIDs where !start.contains(id) {
                    for (from, to) in [(start, start.union([id])), (start.union([id]), start)] {
                        let before = w.plan(open: from), after = w.plan(open: to)
                        let frames = StackMorph.frames(before: before, beforeLayout: Self.layout(s, before),
                                                       after: after, afterLayout: Self.layout(s, after), stack: id)
                        for f in frames {
                            guard let m = StackMorph.minClearance(f.containers) else { continue }
                            if m.value < worst.0 {
                                worst = (m.value, "\(from.contains(id) ? "folding" : "opening") \(id) with \(start.sorted()) open, \(f.at): \(m.between.0)/\(m.between.1)")
                            }
                        }
                    }
                }
            }
            Self.report(s, name, "morph", worst.0, worst.1)
            #expect(worst.0 >= Self.minimum, "\(s.name), \(name): \(worst.1) at \(worst.0) pt")
        }
    }

    /// The zoom between a page and the grid scales the whole grid about the screen's center
    /// (1.06 to 1): the stacks keep at least their resting clearance.
    @Test(arguments: screens)
    func theZoomToTheGridKeepsTheGaps(_ s: Screen) {
        let w = Workspace([2, 3, 2, 4, 2, 3])
        for open in [Set<String>(), ["p1"]] {
            let plan = w.plan(open: open)
            let l = Self.layout(s, plan)
            let rest = Self.atRest(s, plan)
            guard let restMin = StackMorph.minClearance(rest)?.value else { continue }
            for shown in stride(from: 0.0, through: 1.0, by: 0.1) {
                let scaled = rest.map { c in
                    StackMorph.Container(id: c.id, pieces: c.pieces.map { l.zoomScaled($0, shown: shown) }, badge: l.zoomScaled(c.badge, shown: shown))
                }
                let m = StackMorph.minClearance(scaled)?.value ?? .infinity
                #expect(m >= restMin - 0.01, "\(s.name) zoom at \(shown): \(m) < \(restMin)")
            }
        }
    }

    /// The badge stays on its card and clear of the card's close button, "99+" included, on the
    /// narrowest card any of these screens has.
    @Test func theBadgeFitsBesideTheCloseButton() {
        for s in Self.screens {
            let card = OverviewLayout(size: s.size, safeTop: s.safeTop, safeBottom: s.safeBottom, count: 4, columns: s.columns).card(0)
            for count in [2, 9, 10, 99, 100, 120, 999, 12_000] {
                let badge = StackBadgeMetrics.rect(onCard: card, count: count)
                let close = StackBadgeMetrics.closeRect(onCard: card)
                #expect(card.contains(badge), "\(s.name), \(count) tabs: badge \(badge) leaves the card \(card)")
                #expect(StackMorph.clearance(badge, close) >= StackBadgeMetrics.closeClearance,
                        "\(s.name), \(count) tabs: badge \(badge) meets the close button \(close)")
            }
        }
        #expect(StackBadgeMetrics.label(count: 120) == "99+")
        #expect(StackBadgeMetrics.label(count: 99) == "99")
    }
}
