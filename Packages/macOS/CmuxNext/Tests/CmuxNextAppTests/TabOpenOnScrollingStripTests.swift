import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A new tab on a strip that scrolls to show it is whole in view from its first frame.
///
/// 2026-12-08, a film of Cmd-T on a strip full of tabs: the new tab entered cut by the strip's end, and the strip
/// slid for 9 refreshes before the tab was whole. A new tab opened at no width on the previous tab's edge, and the
/// scroll that shows it ran on the same tween as its growth: its right edge stood on the strip's end the whole tween.
///
/// Want: on a strip that has to scroll to show it, the new tab stands at its place, full width, inside the strip's
/// visible bounds, from the first tick, and no other tab jumps on that tick (each starts where it was). Held Cmd-T:
/// each new tab stands whole at the end, and the tabs before it slide out from under it, each at its slot's width on
/// the edge of the tab before it, with no strip between two of them; of a tab before the standing one only what is
/// before its start draws (nothing under its pill, nothing between its pill's end and the strip's end). The same for
/// a reopened tab and a duplicate: the same sync lists them. A tab listed in one sync and selected in the next while
/// it still opens (a reopened tab the daemon lists before the app selects it) stands the same way.
///
/// The seam is `TabCloseMotionTests`': the strip in the app's pane content in no window, each 120 Hz tick read from
/// the layers' animations at the move's begin plus k/120 s. What draws of a tab the pill covers is read the same way,
/// from its mask's path (`TabOcclusion`, `drawn`). Not asked here: the pixels (a film asks that).
@MainActor @Suite(.serialized) struct TabOpenOnScrollingStripTests {
    /// Two device pixels at 2x and a rounding.
    static let edge: CGFloat = 0.75

    enum Case: String, CaseIterable, CustomTestStringConvertible {
        /// Cmd-T: a tab listed at the strip's end, the strip scrolled to its end.
        case new
        /// Reopen Closed Tab: a tab listed at its old slot near the strip's start, the strip scrolled to its end.
        case reopened
        /// Duplicate Tab: a tab listed right after the selected one, which stands at the view's end with more tabs after it.
        case duplicate

        var testDescription: String { rawValue }
    }

    /// The strip's tabs: more than its pane shows at any width a tab takes.
    static let count = 48

    static func tab(_ id: String) -> TabItem { TabItem(id: TabID(id), title: "Tab \(id)") }

    /// The tab selected before the add, and where the new tab is listed.
    static func plan(_ row: Case) throws -> (selected: Int, index: Int) {
        switch row {
        case .new: return (count - 1, count)
        case .reopened: return (count - 1, 2)
        case .duplicate:
            // The first tab the view's end cuts in a strip scrolled to its start: selected, it stands at the view's
            // end, and the tab listed after it is past that end.
            let probe = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(count), selected: "tab0").strip
            var cut: Int?
            for index in 0..<count where cut == nil {
                if let cell = probe.cells[TabID("tab\(index)")], cell.frame.maxX > probe.viewportWidth { cut = index }
            }
            let selected = try #require(cut, "SETUP: \(count) tabs all show in the strip (\(probe.viewportWidth) pt)")
            try #require(selected < count - 1, "SETUP: only the last tab is cut by the view's end")
            return (selected, selected + 1)
        }
    }

    /// A strip of `count` tabs that overflows its pane, at rest, scrolled to show tab `selected` (the selected one).
    static func rig(selected: Int) throws -> TabCloseMotionTests.Rig {
        let id = TabID("tab\(selected)")
        let rig = TabCloseMotionTests.rig(TabCloseMotionTests.tabs(count), selected: id)
        let strip = rig.strip
        // Shown as by a scroll from the strip's start: a tab past the view's end stands at the view's end, the tabs
        // after it past that end. (As the rig makes it, a selected tab from the middle stands at the view's start.)
        strip.scrollOffset = 0
        strip.relayout(animated: false, keepsSelectedInView: true)
        rig.pane.layoutSubtreeIfNeeded()
        try #require(strip.result.isOverflowing, "SETUP: \(count) tabs do not overflow the strip (\(strip.viewportWidth) pt)")
        try #require(TabCloseMotionTests.moveKeys(strip).isEmpty, "SETUP: a strip move runs before the add")
        let frame = try #require(strip.cells[id], "SETUP: the selected tab has no cell").frame
        // Conditions joined by `&&` stand outside the macros in this file: one inside `#require` beside one outside
        // it in the same closure does not compile (the compiler names both autoclosures alike).
        let selectedInView = frame.minX >= strip.scrollMapping.band - edge && frame.maxX <= strip.viewportWidth + edge
        try #require(selectedInView, "SETUP: the selected tab (\(frame)) is not in view (\(strip.scrollMapping.band) to \(strip.viewportWidth))")
        return rig
    }

    /// Lists `item` at `index`, selected, in one sync (a new tab, a reopened one, a duplicate); the media time its
    /// strip move begins.
    static func add(_ item: TabItem, at index: Int, in rig: TabCloseMotionTests.Rig) throws -> CFTimeInterval {
        rig.model.tabs.insert(item, at: index)
        rig.model.selectedID = item.id
        rig.strip.sync(fromModel: true)
        rig.pane.layoutSubtreeIfNeeded()
        let cells = Array(rig.strip.cells.values)
        return try #require(TabCloseMotionTests.latestMoveBegin(cells), "the add started no strip move: the tab was there at once")
    }

    /// The daemon's tab `new` takes stand-in `old`'s place, and its selection, in one sync (`TabStripModel.successors`):
    /// the strip hands it the stand-in's cell.
    static func answer(_ old: String, as new: String, in rig: TabCloseMotionTests.Rig) throws {
        let listed = rig.model.tabs.firstIndex(where: { $0.id == TabID(old) })
        let index = try #require(listed, "SETUP: tab \(old) is not listed")
        rig.model.successors[TabID(new)] = TabID(old)
        rig.model.tabs[index] = tab(new)
        if rig.model.selectedID == TabID(old) { rig.model.selectedID = TabID(new) }
        rig.strip.sync(fromModel: true)
        rig.pane.layoutSubtreeIfNeeded()
    }

    /// What of `cell` draws at media time `time`, as an x range of the strip: what it shows, cut to its mask (the part
    /// the selected pill leaves of it, `TabOcclusion`); nil when none of it draws. The strip's own end cuts nothing here.
    /// Read no earlier than the mask's keyframes begin (later in the same turn than the move's): before them the
    /// mask's model, its end state, would be read.
    static func drawn(_ cell: TabCell, at time: CFTimeInterval) -> (minX: CGFloat, maxX: CGFloat)? {
        let mask = cell.layer.mask
        var at = time
        if let mask, let keyed = TabOcclusion.keys.compactMap({ mask.animation(forKey: $0) }).first {
            at = max(time, mask.convertTime(keyed.beginTime, to: nil))
        }
        let shown = TabCloseMotionTests.shown(cell, at: at)
        var low = shown.x, high = shown.x + shown.width
        if let mask {
            let width = MotionPath(mask, "bounds.size").value(at: at).x
            let start = shown.x + MotionPath(mask, "position").value(at: at).x - mask.anchorPoint.x * width
            low = max(low, start)
            high = min(high, start + width)
        }
        return high - low > 0.01 ? (low, high) : nil
    }

    /// The ticks of one open: its begin plus k/120 s, to its end.
    static func ticks(from begin: CFTimeInterval) throws -> [CFTimeInterval] {
        let seconds = Motion.tabs.duration(MotionTween.tabOpen, in: nil)
        try #require(seconds > 3.0 / 120, "SETUP: the open tween does not animate (\(seconds) s)")
        return (0...Int((seconds * 120).rounded(.up))).map { begin + Double($0) / 120 }
    }

    @Test(arguments: Case.allCases)
    func aTabListedOnAStripThatScrollsToItIsWholeInViewFromItsFirstTick(_ row: Case) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let plan = try Self.plan(row)
            let rig = try Self.rig(selected: plan.selected)
            let strip = rig.strip, offset = strip.scrollOffset, now = CACurrentMediaTime()
            var before: [TabID: CGRect] = [:]
            for (id, cell) in strip.cells {
                let shown = TabCloseMotionTests.shown(cell, at: now)
                before[id] = CGRect(x: shown.x, y: 0, width: shown.width, height: 1)
            }

            let id = TabID("added")
            let begin = try Self.add(Self.tab("added"), at: plan.index, in: rig)
            try #require(abs(strip.scrollOffset - offset) > 0.5, "SETUP: the strip did not have to scroll for the new tab (offset \(offset))")
            let cell = try #require(strip.cells[id], "the new tab has no cell")
            let place = cell.frame, low = strip.scrollMapping.band, high = strip.viewportWidth
            let placeInView = place.width > 20 && place.minX >= low - Self.edge && place.maxX <= high + Self.edge
            try #require(placeInView, "SETUP: the new tab's place (\(place)) is not in view (\(low) to \(high))")

            // Every tick: the new tab at its place, full width, inside the strip's visible bounds.
            let ticks = try Self.ticks(from: begin)
            var off: [String] = []
            for (k, time) in ticks.enumerated() {
                let shown = TabCloseMotionTests.shown(cell, at: time)
                let whole = abs(shown.x - place.minX) <= Self.edge && abs(shown.width - place.width) <= Self.edge
                let inView = shown.x >= low - Self.edge && shown.x + shown.width <= high + Self.edge
                if !whole || !inView { off.append(String(format: "tick %2d: at %.1f, %.1f pt wide", k, shown.x, shown.width)) }
            }
            #expect(off.isEmpty, "the new tab is not whole at its place (\(place.minX), \(place.width) pt wide, view \(low) to \(high)) on \(off.count) ticks:\n\(off.joined(separator: "\n"))")

            // The first tick: every other tab starts where it was (the strip does not jump to make room).
            var jumped: [String] = []
            for (other, was) in before {
                guard let cell = strip.cells[other] else { continue }
                let shown = TabCloseMotionTests.shown(cell, at: begin)
                if abs(shown.x - was.minX) > Self.edge || abs(shown.width - was.width) > Self.edge {
                    jumped.append(String(format: "%@: at %.1f, %.1f pt wide; before the add at %.1f, %.1f pt wide", other.rawValue, shown.x, shown.width, was.minX, was.width))
                }
            }
            #expect(jumped.isEmpty, "\(jumped.count) tabs jump on the first tick:\n\(jumped.sorted().joined(separator: "\n"))")
        }
    }

    /// Held Cmd-T: a second tab listed while the strip still slides for the first. The second stands whole at the
    /// end; the first joins the slide from under its pill at its slot's width, on the edge of the tab before it, its
    /// own end never left of the second's start (no strip between the two). Of the first and of the old last tab only
    /// what is before the second's start draws: nothing under its pill, nothing between its pill's end and the strip's
    /// end. At its slot at the end.
    ///
    /// Two adds with no time between them: the old last tab is still under the pill at the second add, and the first
    /// starts on its end, a slot past the second's place.
    ///
    /// Not asked: that the tabs do not jump on the second add's first tick. The strip moves while the second sync
    /// runs, so no sample taken before it stands for that tick.
    ///
    /// `answered`: between the two adds the daemon's tab takes the first new tab's cell under its own id, as the app's
    /// Cmd-T does (a stand-in, then the daemon's tab of it: `TabCellHandOver`). 2026-12-09, held Cmd-T in the app: a
    /// new tab lay over the tab before it by what the earlier slide still owed, falling on the last key's curve. The
    /// strip looked the standing tab up by the stand-in's id, found no cell, and left it standing.
    @Test(arguments: [false, true])
    func ofTwoTabsListedInARowEachStandsWholeAndTheFirstJoinsTheSlide(answered: Bool) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = try Self.rig(selected: Self.count - 1)
            let strip = rig.strip
            _ = try Self.add(Self.tab("first"), at: Self.count, in: rig)
            let firstID = TabID(answered ? "answered" : "first")
            if answered {
                let standIn = try #require(strip.cells["first"], "the first new tab has no cell")
                try Self.answer("first", as: "answered", in: rig)
                let handed = strip.cells[firstID] === standIn && strip.cells["first"] == nil
                try #require(handed, "SETUP: the daemon's tab did not take the stand-in's cell")
            }
            let begin = try Self.add(Self.tab("second"), at: Self.count + 1, in: rig)
            let first = try #require(strip.cells[firstID], "the first new tab has no cell")
            let second = try #require(strip.cells["second"], "the second new tab has no cell")
            let last = try #require(strip.cells[TabID("tab\(Self.count - 1)")], "the old last tab has no cell")
            let earlier = try #require(strip.cells[TabID("tab\(Self.count - 2)")], "the tab before the old last one has no cell")
            let place = second.frame, low = strip.scrollMapping.band, high = strip.viewportWidth

            let ticks = try Self.ticks(from: begin)
            var off: [String] = []
            for (k, time) in ticks.enumerated() {
                let new = TabCloseMotionTests.shown(second, at: time), joined = TabCloseMotionTests.shown(first, at: time)
                let old = TabCloseMotionTests.shown(last, at: time), older = TabCloseMotionTests.shown(earlier, at: time)
                var wrong: [String] = []
                if abs(new.x - place.minX) > Self.edge || abs(new.width - place.width) > Self.edge || new.x + new.width > high + Self.edge || new.x < low - Self.edge {
                    wrong.append(String(format: "the second new tab is at %.1f, %.1f pt wide", new.x, new.width))
                }
                if abs(joined.x - (old.x + old.width)) > Self.edge {
                    wrong.append(String(format: "the first new tab starts %+.1f pt from the end of the tab before it", joined.x - (old.x + old.width)))
                }
                if joined.x + joined.width < new.x - Self.edge {
                    wrong.append(String(format: "the first new tab ends %.1f pt before the second's start", new.x - (joined.x + joined.width)))
                }
                if abs(joined.width - first.frame.width) > Self.edge {
                    wrong.append(String(format: "the first new tab is %.1f pt wide (its slot: %.1f)", joined.width, first.frame.width))
                }
                if let drawn = Self.drawn(first, at: time), drawn.maxX > place.minX + Self.edge {
                    wrong.append(String(format: "the first new tab draws %.1f pt past the second's start", drawn.maxX - place.minX))
                }
                if let drawn = Self.drawn(last, at: time), drawn.maxX > place.minX + Self.edge {
                    wrong.append(String(format: "the old last tab draws %.1f pt past the second's start", drawn.maxX - place.minX))
                }
                if abs(old.x - (older.x + older.width)) > Self.edge {
                    wrong.append(String(format: "the old last tab starts %+.1f pt from the end of the tab before it", old.x - (older.x + older.width)))
                }
                if !wrong.isEmpty { off.append(String(format: "tick %2d: ", k) + wrong.joined(separator: "; ")) }
            }
            #expect(off.isEmpty, "the second add (its place \(place.minX), \(place.width) pt wide, view \(low) to \(high)) is wrong on \(off.count) ticks:\n\(off.joined(separator: "\n"))")
            let slot = first.frame, end = try #require(ticks.last)
            let rest = TabCloseMotionTests.shown(first, at: end)
            let slotMeets = slot.width > 20 && abs(slot.maxX - place.minX) <= Self.edge
            #expect(slotMeets, "the first new tab's slot is \(slot): want it ending where the second starts (\(place.minX))")
            let atRest = abs(rest.x - slot.minX) <= Self.edge && abs(rest.width - slot.width) <= Self.edge
            #expect(atRest, "the first new tab ends the slide at \(rest.x), \(rest.width) pt wide: its slot is \(slot)")
        }
    }

    /// Held Cmd-T, three keys with no time between them: the third stands whole at the end, and every tab before it
    /// slides on at its slot's width, each on the end of the one before it. Of those tabs only what is before the
    /// third's start draws.
    ///
    /// 2026-12-09, held Cmd-T in the app: the earlier new tabs came out from under the pill narrower than their slots,
    /// titles cut, and grew back. A tab that joined the slide started no wider than the pill hid and grew on the
    /// tween; the next key slid the strip on while it was still short. It now starts at its slot's width, and what
    /// the pill covers of it is masked by the side it is drawn on (`TabStripView.standingSides`).
    @Test func ofThreeTabsListedInARowNoneIsNarrowerThanItsSlotAndOnlyWhatIsBeforeTheThirdDraws() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = try Self.rig(selected: Self.count - 1)
            let strip = rig.strip
            _ = try Self.add(Self.tab("first"), at: Self.count, in: rig)
            _ = try Self.add(Self.tab("second"), at: Self.count + 1, in: rig)
            let begin = try Self.add(Self.tab("third"), at: Self.count + 2, in: rig)
            let third = try #require(strip.cells["third"], "the third new tab has no cell")
            var before: [(name: String, cell: TabCell)] = []
            for name in ["tab\(Self.count - 2)", "tab\(Self.count - 1)", "first", "second"] {
                let cell = try #require(strip.cells[TabID(name)], "tab \(name) has no cell")
                before.append((name, cell))
            }
            let place = third.frame, low = strip.scrollMapping.band, high = strip.viewportWidth

            let ticks = try Self.ticks(from: begin)
            var off: [String] = []
            for (k, time) in ticks.enumerated() {
                var wrong: [String] = []
                let new = TabCloseMotionTests.shown(third, at: time)
                let whole = abs(new.x - place.minX) <= Self.edge && abs(new.width - place.width) <= Self.edge
                let inView = new.x >= low - Self.edge && new.x + new.width <= high + Self.edge
                if !whole || !inView { wrong.append(String(format: "the third new tab is at %.1f, %.1f pt wide", new.x, new.width)) }
                var end: CGFloat?
                for (name, cell) in before {
                    let shown = TabCloseMotionTests.shown(cell, at: time), slot = cell.frame.width
                    if abs(shown.width - slot) > Self.edge {
                        wrong.append(String(format: "%@ is %.1f pt wide (its slot: %.1f)", name, shown.width, slot))
                    }
                    if let end, abs(shown.x - end) > Self.edge {
                        wrong.append(String(format: "%@ starts %+.1f pt from the end of the tab before it", name, shown.x - end))
                    }
                    end = shown.x + shown.width
                    if let drawn = Self.drawn(cell, at: time), drawn.maxX > place.minX + Self.edge {
                        wrong.append(String(format: "%@ draws %.1f pt past the third's start", name, drawn.maxX - place.minX))
                    }
                }
                if !wrong.isEmpty { off.append(String(format: "tick %2d: ", k) + wrong.joined(separator: "; ")) }
            }
            #expect(off.isEmpty, "the third add (its place \(place.minX), \(place.width) pt wide, view \(low) to \(high)) is wrong on \(off.count) ticks:\n\(off.joined(separator: "\n"))")
            let end = try #require(ticks.last)
            var unsettled: [String] = []
            for (name, cell) in before {
                let rest = TabCloseMotionTests.shown(cell, at: end)
                if abs(rest.x - cell.frame.minX) > Self.edge || abs(rest.width - cell.frame.width) > Self.edge {
                    unsettled.append(String(format: "%@ ends the slide at %.1f, %.1f pt wide", name, rest.x, rest.width))
                }
            }
            #expect(unsettled.isEmpty, "\(unsettled.count) tabs do not end the slide at their slots:\n\(unsettled.joined(separator: "\n"))")
        }
    }

    /// Reopen Closed Tab with no stand-in: the daemon lists the tab first, not selected, and the app selects it on the
    /// reply, in the next sync, while the tab still opens. From that sync's first tick it stands whole at its place in
    /// view, as a tab selected in the sync that lists it does, and the tab before it slides out from under it.
    ///
    /// 2026-12-09, Shift-Cmd-T in the app: the reopened tab came in cut by the strip's end and was whole only when the
    /// scroll had settled. The selection alone scrolled to it on the reveal's spring.
    ///
    /// Not asked: a tab selected after its open ended. It scrolls in as any tab switch does.
    @Test func aTabSelectedWhileItStillOpensStandsWholeInViewFromThatTick() throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = try Self.rig(selected: Self.count - 1)
            let strip = rig.strip, offset = strip.scrollOffset
            let id = TabID("added")
            rig.model.tabs.insert(Self.tab("added"), at: Self.count)
            strip.syncFromModel()
            rig.pane.layoutSubtreeIfNeeded()
            let cell = try #require(strip.cells[id], "the listed tab has no cell")
            let last = try #require(strip.cells[TabID("tab\(Self.count - 1)")], "the old last tab has no cell")
            try #require(abs(strip.scrollOffset - offset) <= 0.5, "SETUP: the strip scrolled for a tab that is not selected")
            let opens = strip.isOpening(id)
            try #require(opens, "SETUP: the listed tab does not open (no strip move on it, or as wide as its slot at once)")

            rig.model.selectedID = id
            strip.syncFromModel()
            rig.pane.layoutSubtreeIfNeeded()
            try #require(abs(strip.scrollOffset - offset) > 0.5, "SETUP: the strip did not have to scroll for the selected tab (offset \(offset))")
            let begun = TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values))
            let begin = try #require(begun, "the selection started no strip move")
            let place = cell.frame, low = strip.scrollMapping.band, high = strip.viewportWidth
            let placeInView = place.width > 20 && place.minX >= low - Self.edge && place.maxX <= high + Self.edge
            try #require(placeInView, "SETUP: the tab's place (\(place)) is not in view (\(low) to \(high))")

            let ticks = try Self.ticks(from: begin)
            var off: [String] = []
            for (k, time) in ticks.enumerated() {
                let shown = TabCloseMotionTests.shown(cell, at: time), old = TabCloseMotionTests.shown(last, at: time)
                var wrong: [String] = []
                if abs(shown.x - place.minX) > Self.edge || abs(shown.width - place.width) > Self.edge {
                    wrong.append(String(format: "the tab is at %.1f, %.1f pt wide", shown.x, shown.width))
                }
                if old.x + old.width < shown.x - Self.edge {
                    wrong.append(String(format: "the tab before it ends %.1f pt before its start", shown.x - (old.x + old.width)))
                }
                if let drawn = Self.drawn(last, at: time), drawn.maxX > place.minX + Self.edge {
                    wrong.append(String(format: "the tab before it draws %.1f pt past its start", drawn.maxX - place.minX))
                }
                if !wrong.isEmpty { off.append(String(format: "tick %2d: ", k) + wrong.joined(separator: "; ")) }
            }
            #expect(off.isEmpty, "the tab selected as it opens (at \(place.minX), \(place.width) pt wide, view \(low) to \(high)) is wrong on \(off.count) ticks:\n\(off.joined(separator: "\n"))")
        }
    }
}
