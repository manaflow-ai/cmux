#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif

/// What the grid draws of its stacks at one moment of a stack opening or
/// folding: each stack's glass (the encasement's row and bridge rects, the
/// rim's half width included) and its count badge. `StackClearanceTests`
/// samples it to prove that no stack's container ever touches another's.
///
/// This is the grid's current choreography, written down: every encasement's
/// rows and every badge move in a straight line from where the grid had them
/// to where it will have them, all on one spring (`StackOutlineShape`'s
/// `animatableData`, the cards' reflow).
enum StackMorph {
    /// How far the encasement reaches past its cards.
    static let pad: CGFloat = 6
    /// Half the rim's 0.75 pt stroke, outside the outline.
    static let rimOutset: CGFloat = 0.375

    struct Container: Equatable {
        var id: String
        /// The glass: rows and bridges (their rounded corners drawn inside these rects).
        var pieces: [CGRect]
        var badge: CGRect
        var all: [CGRect] { pieces + [badge] }
    }

    /// The morph sampled from start to rest: `samples` moments (and the
    /// spring's overshoot), each labelled with where it is.
    static func frames(before: TabStackPlan, beforeLayout: OverviewLayout, after: TabStackPlan, afterLayout: OverviewLayout,
                       stack: String, samples: Int = 40) -> [(at: String, containers: [Container])] {
        (0...samples + 1).map { i in
            // The last sample is the spring's overshoot (response 0.44, damping 0.84: about 1%).
            let t = i > samples ? 1.01 : CGFloat(i) / CGFloat(samples)
            return ("t=\(String(format: "%.3f", Double(t)))",
                    containers(before: before, beforeLayout: beforeLayout, after: after, afterLayout: afterLayout, stack: stack, t: t))
        }
    }

    /// One moment: `before` and `after` are the grid's plans and layouts on
    /// either side of the toggle of `stack`; `t` runs 0 to 1 (a little past 1
    /// at the spring's overshoot).
    static func containers(before: TabStackPlan, beforeLayout: OverviewLayout, after: TabStackPlan, afterLayout: OverviewLayout,
                           stack _: String, t: CGFloat) -> [Container] {
        var out: [Container] = []
        for s in after.stacks {
            guard let b = before.stacks.first(where: { $0.id == s.id }) else { continue }
            let from = StackOutlineRects.make(layout: beforeLayout, first: b.anchor, count: b.slots, pad: pad)
            let to = StackOutlineRects.make(layout: afterLayout, first: s.anchor, count: s.slots, pad: pad)
            let rects = StackOutlineRects(a: lerp(from.a, to.a, t), b: lerp(from.b, to.b, t), c: lerp(from.c, to.c, t))
            let badge = lerp(StackBadgeMetrics.rect(onCard: beforeLayout.card(b.anchor), count: b.members.count),
                             StackBadgeMetrics.rect(onCard: afterLayout.card(s.anchor), count: s.members.count), t)
            out.append(Container(id: s.id, pieces: glass(rects, layout: afterLayout), badge: badge))
        }
        return out
    }

    /// The outline's pieces (rows and the bridges between them), grown by the rim.
    static func glass(_ rects: StackOutlineRects, layout: OverviewLayout) -> [CGRect] {
        let (rows, bridges) = rects.pieces(maxGap: OverviewLayout.rowGap + 2, overlap: layout.cardRadius + pad)
        return (rows + bridges).filter { $0.width > 0.5 && $0.height > 0.5 }.map { $0.insetBy(dx: -rimOutset, dy: -rimOutset) }
    }

    static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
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
