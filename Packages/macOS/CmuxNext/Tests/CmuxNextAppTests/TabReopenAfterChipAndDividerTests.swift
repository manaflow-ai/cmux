import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A reopened tab opens in its own slot from its first frame: after the chip of the group it closed in, past the
/// gap that ends the pinned tabs. The close's mirror (`TabClosePastChipAndDividerTests`).
///
/// 2026-12-08, the film of Reopen Closed Tab on a group's first tab: the tab's stand-in stood BEFORE the group's
/// chip for 2 refreshes, then tab and chip crossed for about 5, with empty strip between the tab and the next
/// member (edge problems on 11 refreshes, the stand-in a chip's width before its place). The stand-in was a tab of
/// no group, and the strip puts a group's chip before the group's first member; the daemon lists a reopened tab
/// with no group too, before it puts the tab back in its group. And on the first tab after the pinned ones: the
/// stand-in opened on the last pinned tab's own edge and slid over the divider to its slot, the pinned tabs' gap
/// opening before it and closing after it (edge problems on 6 refreshes).
///
/// Want: the reopened tab stands in its own slot after the chip from its first frame, on the chip's edge on
/// every tick (the chip never under or over it), and no strip shows between it and the next tab.
///
/// Two seams. The slot and the group: `Array<TabItem>.placing(_:after:inPagesSlot:joining:rejoining:)`, the
/// strip `NewTabSuccession` lists while a tab is made. The frames: `TabCloseMotionTests`' strip in the app's pane
/// content in no window, each 120 Hz tick read from the layers' animations at the move's begin plus k/120 s. Not
/// asked here: the key through the app and the daemon (`ReopenShowsInItsTurnTests`).
@MainActor @Suite(.serialized) struct TabReopenAfterChipAndDividerTests {
    typealias Close = TabClosePastChipAndDividerTests

    static func tab(_ id: String, in group: TabGroupID? = nil, pinned: Bool = false) -> TabItem {
        TabItem(id: TabID(id), title: "Tab \(id)", isPinned: pinned, groupID: group)
    }

    /// The tabs in order, each with its group: "a new:G g2:G".
    static func listed(_ tabs: [TabItem]) -> String {
        tabs.map { tab in tab.id.rawValue + (tab.groupID.map { ":" + $0.rawValue } ?? "") }.joined(separator: " ")
    }

    /// The strip as it lists a tab that comes back: in the group it closed in when its slot is beside a member,
    /// right after its anchor when that is a member, before the group's first tab when the slot is that tab's.
    @Test func aReopenedTabIsListedInTheGroupItClosedInBesideAMember() {
        let a = Self.tab("a"), b = Self.tab("b"), pin = Self.tab("p", pinned: true), other = Self.tab("h", in: "H")
        let g1 = Self.tab("g1", in: "G"), g2 = Self.tab("g2", in: "G"), g3 = Self.tab("g3", in: "G")
        let new = Self.tab("new"), named = Self.tab("new", in: "G"), elsewhere = Self.tab("new", in: "H")
        let rows: [(name: String, tabs: [TabItem], item: TabItem, anchor: TabID?, closedIn: TabGroupID?, want: String)] = [
            ("the group's first tab, a plain tab before the chip", [a, g2, g3, b], new, "a", "G", "a new:G g2:G g3:G b"),
            ("the group's first tab, the strip's first", [g2, g3, b], new, nil, "G", "new:G g2:G g3:G b"),
            ("the group's first tab after the pinned tabs", [pin, g2, g3], new, "p", "G", "p new:G g2:G g3:G"),
            ("the group's first tab after another group", [other, g2, g3], new, "h", "G", "h:H new:G g2:G g3:G"),
            ("a middle member", [a, g1, g3, b], new, "g1", "G", "a g1:G new:G g3:G b"),
            ("the last member", [a, g1, g2, b], new, "g2", "G", "a g1:G g2:G new:G b"),
            ("a middle member once its record names the group", [a, g1, g3, b], named, "g1", "G", "a g1:G new:G g3:G b"),
            ("the first member once its record names the group", [a, g2, g3, b], named, "a", "G", "a new:G g2:G g3:G b"),
            ("a tab that closed in no group, after a group's last tab", [a, g1, g2, b], new, "g2", nil, "a g1:G g2:G new b"),
            ("a tab whose group is not beside its slot", [a, b], new, "a", "G", "a new b"),
            ("a tab whose record names another group", [a, g2, g3], elsewhere, "a", "G", "a new:H g2:G g3:G"),
        ]
        for row in rows {
            let got = Self.listed(row.tabs.placing(row.item, after: row.anchor, inPagesSlot: false, joining: false, rejoining: row.closedIn))
            #expect(got == row.want, "\(row.name): the strip lists \(got), want \(row.want)")
        }
    }

    /// Lists `item` at `index` in one sync (a tab that opens) and returns, per tick of its open: how far its left
    /// edge is from `before`'s right edge, how far `after`'s left edge is from its right edge, and where `before`'s
    /// right edge is.
    static func open(_ item: TabItem, at index: Int, in rig: TabCloseMotionTests.Rig, before: CALayer, after: TabID) throws -> [(lead: CGFloat, trail: CGFloat, edge: CGFloat)] {
        let strip = rig.strip
        try #require(TabCloseMotionTests.moveKeys(strip).isEmpty, "SETUP: a strip move runs before the open")
        rig.model.tabs.insert(item, at: index)
        strip.sync(fromModel: true)
        rig.pane.layoutSubtreeIfNeeded()
        let cell = try #require(strip.cells[item.id], "the opened tab has no cell")
        let next = try #require(strip.cells[after])
        let begin = try #require(TabCloseMotionTests.latestMoveBegin([cell]), "the open started no strip move: the tab was there at once")
        let seconds = Motion.tabs.duration(MotionTween.tabOpen, in: nil)
        try #require(seconds > 3.0 / 120, "SETUP: the open tween does not animate (\(seconds) s)")
        return (0...Int((seconds * 120).rounded(.up))).map { k -> (lead: CGFloat, trail: CGFloat, edge: CGFloat) in
            let time = begin + Double(k) / 120
            let opening = TabCloseMotionTests.shown(cell, at: time)
            // The right edge `before` shows on this tick, its width's own move counted.
            let edge = MotionPath(before, "position").value(at: time).x + (1 - before.anchorPoint.x) * MotionPath(before, "bounds.size").value(at: time).x
            return (lead: opening.x - edge, trail: TabCloseMotionTests.shown(next, at: time).x - (opening.x + opening.width), edge: edge)
        }
    }

    static func table(_ frames: [(lead: CGFloat, trail: CGFloat, edge: CGFloat)]) -> String {
        frames.enumerated().map { String(format: "tick %2d: %+6.1f pt after what stands before it (its edge at %6.1f), the next tab %+6.1f pt after it", $0.offset, $0.element.lead, $0.element.edge, $0.element.trail) }
            .joined(separator: "\n")
    }

    /// The group's first tab opens (listed in its group, as a reopened one is): on every tick its left edge is
    /// where the chip ends and the next member's left edge is its right edge. Where that edge is, is not asked:
    /// this strip's tabs share its width, so the tab before the chip narrows to make room and the chip slides
    /// with it (26 pt here), the opening tab on its edge all the way.
    @Test func aGroupsFirstTabOpensAtTheChipsEdge() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            // The strip after the close of g1: a, then g2 g3 in the group G, then b and h.
            let rig = Close.rig(Close.grouped.filter { $0.id != "g1" }, groups: Close.groups, selected: "a")
            let strip = rig.strip
            let chip = try #require(strip.groups.chips["G"], "SETUP: the group has no chip").layer
            let member = try #require(strip.cells["g2"])
            let lead = member.layer.frame.minX - chip.frame.maxX
            try #require(chip.frame.width > 8 && abs(lead) < 12, "SETUP: the chip (\(chip.frame)) does not stand before the group's first tab (\(member.layer.frame))")

            let frames = try Self.open(Self.tab("g1", in: "G"), at: 1, in: rig, before: chip, after: "g2")
            // An open may start `openStartWidth` under what stands before it (0 today: our tabs do not overlap).
            let under = strip.metrics.chrome.openStartWidth
            let off = frames.filter { $0.lead - lead > 0.5 || $0.lead - lead < -under - 0.5 || abs($0.trail) > 0.75 }
            #expect(off.isEmpty, "the group's first tab left the chip's edge or the next member on \(off.count) of \(frames.count) ticks (\(lead) pt after the chip at rest):\n\(Self.table(frames))")
            let first = try #require(strip.cells["g1"])
            #expect(abs(first.layer.frame.minX - chip.frame.maxX - lead) < 0.5,
                    "the open ends with the group's first tab at \(first.layer.frame) and the chip at \(chip.frame): want the tab \(lead) pt after the chip")
        }
    }

    /// The first tab after the pinned ones opens: it stands past the pinned tabs' gap on every tick, edge to edge
    /// with the next tab. A later plain tab opens on the tab before it, as before.
    @Test func theFirstTabAfterThePinnedOnesOpensPastTheirGap() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let items = TabCloseMotionTests.tabs(6, pinned: 2)
            // The strip after the close of the first plain tab.
            let rig = TabCloseMotionTests.rig(items.filter { $0.id != items[2].id }, selected: items[5].id)
            let strip = rig.strip
            let gap = strip.metrics.pinnedGroupGap
            let pinned = try #require(strip.cells[items[1].id]).layer
            let next = try #require(strip.cells[items[3].id])
            let rest = pinned.frame.maxX
            try #require(gap > 0.5 && abs(next.layer.frame.minX - rest - gap) < 0.5,
                         "SETUP: the first plain tab (\(next.layer.frame)) is not \(gap) pt after the last pinned one (\(pinned.frame))")

            let frames = try Self.open(items[2], at: 2, in: rig, before: pinned, after: items[3].id)
            let under = strip.metrics.chrome.openStartWidth
            let off = frames.filter { $0.lead - gap > 0.5 || $0.lead - gap < -under - 0.5 || abs($0.trail) > 0.75 || abs($0.edge - rest) > 0.5 }
            #expect(off.isEmpty, "the first plain tab left its place \(gap) pt after the pinned tabs or the next tab on \(off.count) of \(frames.count) ticks:\n\(Self.table(frames))")

            let later = TabCloseMotionTests.rig(items.filter { $0.id != items[3].id }, selected: items[5].id)
            let before = try #require(later.strip.cells[items[2].id]).layer
            let plain = try Self.open(items[3], at: 3, in: later, before: before, after: items[4].id)
            let stays = plain.allSatisfy { $0.lead <= 0.5 && $0.lead >= -under - 0.5 && abs($0.trail) <= 0.75 }
            #expect(stays, "a later plain tab left the tab before it:\n\(Self.table(plain))")
        }
    }
}
