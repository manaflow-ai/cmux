#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif

/// How a stack opens and folds in the grid, and what the grid draws of its
/// stacks at each moment: each stack's glass (the encasement's row and
/// bridge rects, the rim's half width included) and its count badge.
/// `StackClearanceTests` samples it to prove that no stack's container ever
/// comes within `StackOutlineRects.gap` of another's; `TabsScreen.toggleStack`
/// and `TabOverview` run the same steps.
///
/// Nothing travels through another stack's space (Aziz, 2026-12-02, on
/// stacks side by side). Moving every container in a straight line between
/// its old and new slot (the first build) swept a stack that wraps to the
/// next row diagonally through its neighbours, and the stacks after it
/// crossed each other. Instead:
///
/// - Opening: the cards after the stack fade out where they are (`fade`);
///   the grid takes its open layout with them hidden; then the glass grows
///   slot by slot in reading order (`reveal` 1 → n, inside the slots the open
///   stack owns), each tab appearing as the glass reaches it, while the
///   cards after it fade in at their new slots, which the stack never reaches.
/// - Folding: the glass shrinks back in reverse reading order (inside the
///   open stack's slots) while the cards after it fade out where they are;
///   the grid takes its folded layout; they fade in at their new slots.
enum StackMorph {
    /// How far the encasement reaches past its cards (the bottom: `StackOutlineRects.bottomPad`).
    static let pad: CGFloat = 6
    /// Half the rim's 0.75 pt stroke, outside the outline.
    static let rimOutset: CGFloat = 0.375
    /// The fade of the cards after the stack, out before it grows and in after it folds (seconds).
    static let fade: Double = 0.12

    struct Container: Equatable {
        var id: String
        /// The glass: rows and bridges (their rounded corners drawn inside these rects).
        var pieces: [CGRect]
        var badge: CGRect
        var all: [CGRect] { pieces + [badge] }
    }

    /// The grid cards that change slot when `stack` opens or folds: every
    /// card after it. They fade instead of travelling.
    static func movers(_ plan: TabStackPlan, stack id: String) -> Set<String> {
        guard let s = plan.stacks.first(where: { $0.id == id }) else { return [] }
        return Set(plan.visible.dropFirst(s.anchor + s.slots))
    }

    /// How many of a stack's slots its glass covers: 1 folded, n open, and
    /// in between while it grows or shrinks (`reveal`).
    static func reveal(_ stack: TabStackPlan.Stack, _ reveals: [String: CGFloat]) -> CGFloat {
        min(CGFloat(stack.slots), max(1, reveals[stack.id] ?? CGFloat(stack.slots)))
    }

    /// How visible member `index` (0 is the front card) of a stack whose
    /// glass covers `reveal` slots is: it appears as the glass crosses its slot.
    static func memberOpacity(index: Int, reveal: CGFloat) -> Double {
        index == 0 ? 1 : Double(min(1, max(0, reveal - CGFloat(index))))
    }

    /// The containers the grid draws for `plan` in `layout`, with each
    /// stack's glass covering `reveals[id]` slots and the stacks anchored on
    /// a `hidden` card left out (faded out).
    static func containers(_ plan: TabStackPlan, _ layout: OverviewLayout, reveals: [String: CGFloat] = [:],
                           hidden: Set<String> = []) -> [Container] {
        plan.stacks.compactMap { s in
            guard s.anchor < plan.visible.count, !hidden.contains(plan.visible[s.anchor]) else { return nil }
            let rects = StackOutlineRects.make(layout: layout, first: s.anchor, count: reveal(s, reveals), pad: pad)
            return Container(id: s.id, pieces: glass(rects, layout: layout),
                             badge: StackBadgeMetrics.rect(onCard: layout.card(s.anchor), count: s.members.count))
        }
    }

    /// The morph sampled from start to rest, each moment labelled with its
    /// step. Everything with any opacity counts as drawn: a fading card is
    /// in its place for the whole fade.
    static func frames(before: TabStackPlan, beforeLayout: OverviewLayout, after: TabStackPlan, afterLayout: OverviewLayout,
                       stack id: String, samples: Int = 40) -> [(at: String, containers: [Container])] {
        guard let open = after.stacks.first(where: { $0.id == id }) ?? before.stacks.first(where: { $0.id == id }) else { return [] }
        let opening = after.stacks.first(where: { $0.id == id })?.isOpen == true
        let n = CGFloat(open.members.count)
        // The spring overshoots about 1% (response 0.44, damping 0.84): past the end, clamped by `reveal`.
        let ts = (0...samples).map { CGFloat($0) / CGFloat(samples) } + [1.01]
        if opening {
            // 1. The cards after the stack fade out where they are; nothing moves.
            let fadeOut = [("fade out", containers(before, beforeLayout))]
            // 2. Open layout; the glass grows 1 → n; the cards after it fade in at their new slots.
            let grow = ts.map { t in
                ("grow t=\(String(format: "%.3f", Double(t)))", containers(after, afterLayout, reveals: [id: 1 + (n - 1) * t]))
            }
            return fadeOut + grow
        }
        // 1. The glass shrinks n → 1 in the open layout; the cards after it fade out where they are.
        let shrink = ts.map { t in
            ("shrink t=\(String(format: "%.3f", Double(t)))", containers(before, beforeLayout, reveals: [id: n - (n - 1) * t]))
        }
        // 2. Folded layout; the cards after it fade in at their new slots.
        return shrink + [("fade in", containers(after, afterLayout))]
    }

    /// The outline's pieces (rows and the bridges between them), grown by the rim.
    static func glass(_ rects: StackOutlineRects, layout: OverviewLayout) -> [CGRect] {
        let (rows, bridges) = rects.pieces(maxGap: OverviewLayout.rowGap + StackOutlineRects.titleSpill, overlap: layout.cardRadius + pad)
        return (rows + bridges).filter { $0.width > 0.5 && $0.height > 0.5 }.map { $0.insetBy(dx: -rimOutset, dy: -rimOutset) }
    }

    /// Clear space between two rects: the larger of the gaps along x and y
    /// (positive: apart by at least that much); negative when they overlap,
    /// by the smaller overlap.
    static func clearance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(b.minX - a.maxX, a.minX - b.maxX, b.minY - a.maxY, a.minY - b.maxY)
    }

    /// The smallest clearance between any two different stacks' containers.
    static func minClearance(_ containers: [Container]) -> (value: CGFloat, between: (String, String))? {
        var best: (CGFloat, (String, String))?
        for i in containers.indices {
            for j in containers.indices where j > i {
                for p in containers[i].all {
                    for q in containers[j].all {
                        let c = clearance(p, q)
                        if best == nil || c < best!.0 { best = (c, (containers[i].id, containers[j].id)) }
                    }
                }
            }
        }
        return best.map { (value: $0.0, between: $0.1) }
    }
}
