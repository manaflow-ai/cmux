import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A closing tab shrinks where it stands, behind what stands before it: the chip of its group, the gap that ends
/// the pinned tabs. Chrome keeps a group's header in place while the group's first tab closes at its edge.
///
/// cmux pinned every closing tab to the right edge of the tab before it (`closingAnchor`, `pinClosingTabs`). For a
/// group's first tab that edge is before the chip, for the first tab after the pinned ones it is before their gap:
/// the tab slid under the chip (over the divider) while it shrank, and the chip's width (the gap) opened as empty
/// strip between it and the next tab. Traced in the base app: a group's first tab closed with its neighbours 13 to
/// 53 pt apart on 14 ticks.
///
/// The seam is `TabCloseMotionTests`': the strip in the app's pane content in no window, each 120 Hz tick read from
/// the layers' animations at the move's begin plus k/120 s.
@MainActor @Suite(.serialized) struct TabClosePastChipAndDividerTests {
    static func rig(_ tabs: [TabItem], groups: [TabGroupItem] = [], selected: TabID) -> TabCloseMotionTests.Rig {
        let reveal = LaunchReveal()
        reveal.markAllReady()
        let model = TabStripModel(tabs: tabs, groups: groups, selectedID: selected)
        let pane = PaneContentView(stripModel: model, reveal: reveal)
        pane.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        pane.stripView.sync(fromModel: true)
        pane.layoutSubtreeIfNeeded()
        return TabCloseMotionTests.Rig(model: model, pane: pane)
    }

    /// a, then g1 g2 g3 in the group G, then b and h, h alone in the group H.
    static var grouped: [TabItem] {
        [TabItem(id: "a", title: "Tab a"), TabItem(id: "g1", title: "Tab g1", groupID: "G"), TabItem(id: "g2", title: "Tab g2", groupID: "G"),
         TabItem(id: "g3", title: "Tab g3", groupID: "G"), TabItem(id: "b", title: "Tab b"), TabItem(id: "h", title: "Tab h", groupID: "H")]
    }

    static let groups = [TabGroupItem(id: "G", name: "Group"), TabGroupItem(id: "H", name: "Other")]

    /// Closes `closed` in one sync and returns, per tick of the close of `watched` (one of them): how far its left
    /// edge is from `before`'s right edge, and how far `after`'s left edge is from its right edge.
    static func close(_ closed: [TabID], in rig: TabCloseMotionTests.Rig, watched: TabID, before: CALayer, after: TabID) throws -> [(lead: CGFloat, trail: CGFloat)] {
        let strip = rig.strip
        try #require(TabCloseMotionTests.moveKeys(strip).isEmpty, "SETUP: a strip move runs before the close")
        rig.model.tabs.removeAll { closed.contains($0.id) }
        strip.sync(fromModel: true)
        rig.pane.layoutSubtreeIfNeeded()
        let cell = try #require(strip.cells[watched], "the closed tab left the strip in the close's frame: no shrink")
        let next = try #require(strip.cells[after])
        let begin = try #require(TabCloseMotionTests.moveBegin([cell]), "the close started no strip move")
        let seconds = Motion.tabs.duration(MotionTween.tabClose, in: nil)
        try #require(seconds > 3.0 / 120, "SETUP: the close tween does not animate (\(seconds) s)")
        return (0...Int((seconds * 120).rounded(.up))).map { k -> (lead: CGFloat, trail: CGFloat) in
            let time = begin + Double(k) / 120
            let closing = TabCloseMotionTests.shown(cell, at: time)
            // The right edge `before` shows on this tick, its width's own move counted.
            let edge = MotionPath(before, "position").value(at: time).x + (1 - before.anchorPoint.x) * MotionPath(before, "bounds.size").value(at: time).x
            return (lead: closing.x - edge, trail: TabCloseMotionTests.shown(next, at: time).x - (closing.x + closing.width))
        }
    }

    static func table(_ frames: [(lead: CGFloat, trail: CGFloat)]) -> String {
        frames.enumerated().map { String(format: "tick %2d: %+6.1f pt after what stands before it, the next tab %+6.1f pt after it", $0.offset, $0.element.lead, $0.element.trail) }
            .joined(separator: "\n")
    }

    /// The group's first tab closes: on every tick its left edge is where the chip ends (as far from the chip's
    /// layer as it was at rest) and the next member's left edge is its right edge.
    @Test func aGroupsFirstTabClosesAtTheChipsEdge() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = Self.rig(Self.grouped, groups: Self.groups, selected: "a")
            let strip = rig.strip
            let chip = try #require(strip.groups.chips["G"], "SETUP: the group has no chip").layer
            let first = try #require(strip.cells["g1"])
            let lead = first.layer.frame.minX - chip.frame.maxX
            try #require(chip.frame.width > 8 && abs(lead) < 12, "SETUP: the chip (\(chip.frame)) does not stand before the group's first tab (\(first.layer.frame))")

            let frames = try Self.close(["g1"], in: rig, watched: "g1", before: chip, after: "g2")
            let anchor: TabID? = try #require(strip.closingAnchors["g1"], "the closing tab has no anchor")
            #expect(anchor == TabID.groupChip("G"), "the group's first tab is pinned to \(String(describing: anchor)), not to its group's chip")
            // A close may end the tab `closeEndWidth` under what stands before it (0 today: our tabs do not overlap).
            let under = strip.metrics.chrome.closeEndWidth
            let off = frames.filter { $0.lead - lead > 0.5 || $0.lead - lead < -under - 0.5 || abs($0.trail) > 0.75 }
            #expect(off.isEmpty, "the group's first tab left the chip's edge or the next member on \(off.count) of \(frames.count) ticks (\(lead) pt after the chip at rest):\n\(Self.table(frames))")
        }
    }

    /// Two first members close in one change: both stay on the chip. A later member stays on the member before it,
    /// a group's only tab on the tab before the group (its chip goes with it), as before.
    @Test func onlyAFirstMemberWhoseChipStaysIsPinnedToTheChip() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            @MainActor func anchors(closing closed: [TabID]) throws -> [TabID?] {
                let rig = Self.rig(Self.grouped, groups: Self.groups, selected: "a")
                rig.model.tabs.removeAll { closed.contains($0.id) }
                if closed.contains("h") { rig.model.groups.removeAll { $0.id == "H" } }
                rig.strip.sync(fromModel: true)
                rig.pane.layoutSubtreeIfNeeded()
                var found: [TabID?] = []
                for id in closed {
                    let anchor: TabID? = try #require(rig.strip.closingAnchors[id], "\(id.rawValue) closes with no anchor")
                    found.append(anchor)
                }
                return found
            }
            let chip: TabID? = TabID.groupChip("G")
            let cases: [(closed: [TabID], want: [TabID?])] = [
                (["g1", "g2"], [chip, chip]), (["g2"], ["g1"]), (["g3"], ["g2"]), (["h"], ["b"]), (["g1", "g2", "g3"], ["a", "a", "a"]),
            ]
            for one in cases {
                let got = try anchors(closing: one.closed)
                let names = one.closed.map { $0.rawValue }
                let pins = got.map { $0?.rawValue ?? "the strip's start" }
                #expect(got == one.want, "closing \(names): pinned to \(pins)")
            }
        }
    }

    /// The first tab after the pinned ones closes: it stays past the pinned tabs' gap on every tick, edge to edge
    /// with the next tab. A pinned tab and a later plain tab close on the tab before them, as before.
    @Test func theFirstTabAfterThePinnedOnesClosesPastTheirGap() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let items = TabCloseMotionTests.tabs(6, pinned: 2)
            let rig = Self.rig(items, selected: items[5].id)
            let strip = rig.strip
            let gap = strip.metrics.pinnedGroupGap
            let pinned = try #require(strip.cells[items[1].id]).layer
            let first = try #require(strip.cells[items[2].id])
            try #require(gap > 0.5 && abs(first.layer.frame.minX - pinned.frame.maxX - gap) < 0.5,
                         "SETUP: the first plain tab (\(first.layer.frame)) is not \(gap) pt after the last pinned one (\(pinned.frame))")

            let frames = try Self.close([items[2].id], in: rig, watched: items[2].id, before: pinned, after: items[3].id)
            let under = strip.metrics.chrome.closeEndWidth
            let off = frames.filter { $0.lead - gap > 0.5 || $0.lead - gap < -under - 0.5 || abs($0.trail) > 0.75 }
            #expect(off.isEmpty, "the first plain tab left its place \(gap) pt after the pinned tabs or the next tab on \(off.count) of \(frames.count) ticks:\n\(Self.table(frames))")

            let later = Self.rig(items, selected: items[5].id)
            let before = try #require(later.strip.cells[items[2].id]).layer
            let plain = try Self.close([items[3].id], in: later, watched: items[3].id, before: before, after: items[4].id)
            let stays = plain.allSatisfy { $0.lead <= 0.5 && $0.lead >= -under - 0.5 && abs($0.trail) <= 0.75 }
            #expect(stays, "a later plain tab left the tab before it:\n\(Self.table(plain))")
        }
    }
}
