import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The list under a lifted open group's card at a lift that is not the first. User, 2026-12-08: "dragging an open
/// group has improved but there is still a considerable delay before the drag follows my cursor for the first time"
/// (spelling corrected). Counted on a build: lift an open group, let it go where it lifted, lift it again, and the
/// list under the card is empty for 7 to 8 refreshes, then its rows slide in from the window's edge. A first lift
/// has them in its frame. The rows under the card rest far under the window; the drop's reload sent their views
/// there on a spring and kept them, and the next lift's look moved each back on a spring over the whole distance.
/// A view left far past the window now comes into the look at its slot, and the views a drop leaves there park
/// when its card has landed. Counts, identities and frames, not times: they never flake. Prints `LIFT-FAR-ROWS`
/// lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarLiftFarRowsThereTests {
    /// An open group that fills a 600 pt window, loose workspaces under it; no view parked, no spare made.
    typealias Look = SidebarDragLookRowReuseTests

    /// The rows that have a view and rest past the rows the list keeps views for (the realization rect and the
    /// prune's margin): what a scroll's prune would park.
    static func far(_ list: SidebarListView) -> [SidebarRowKey] {
        let keep = list.realizationRect().insetBy(dx: 0, dy: -SidebarStyle.pruneMargin)
        return list.rowViews.keys.filter { key in list.displayed.row(for: key).map { !list.frame(for: $0).intersects(keep) } ?? false }
    }

    /// How far from its frame `view` is drawn before a frame has run: what the additive springs on its layer carry
    /// at their start.
    static func carried(_ view: NSView) -> CGFloat {
        var y: CGFloat = 0
        for key in view.layer?.animationKeys() ?? [] {
            guard let spring = view.layer?.animation(forKey: key) as? CASpringAnimation, spring.isAdditive,
                  spring.keyPath == "position", let from = spring.fromValue as? NSValue else { continue }
            y += from.pointValue.y
        }
        return abs(y)
    }

    /// Folds or unfolds the group, with no motion: the rows stand where a fold's move ends, and the rows that had a
    /// view keep it, as a move keeps them until it ends.
    static func fold(_ sidebar: SidebarView, _ collapsed: Bool) throws {
        var sections = sidebar.model.sections
        guard case var .group(group) = try #require(sections.first?.nodes.first) else {
            Issue.record("the list does not start with the group")
            return
        }
        group.isCollapsed = collapsed
        sections[0].nodes[0] = .group(group)
        sidebar.model.sections = sections
        sidebar.list.reload(animated: false)
    }

    @Test func aLiftAfterTheGroupWasLetGoWhereItLiftedHasTheRowsTheFirstLiftHadAtTheirSlots() throws {
        let (sidebar, window) = Look.make(members: 40, under: 80)
        defer { window.close() }
        let list = sidebar.list
        let rest = Set(list.rowViews.keys)
        try Look.lift(list)
        let first = Look.reached(list)
        let entered = first.filter { !rest.contains($0.key) }
        try #require(entered.count >= 8, "the lift brought only \(entered.count) rows into the window")
        let places = Dictionary(first.map { ($0.key, list.drawnFrame(for: $0)) }, uniquingKeysWith: { one, _ in one })
        // Let go where it lifted: the rows the lift brought in go back under the window.
        Look.end(list)
        let left = Self.far(list)
        #expect(left.isEmpty, "\(left.count) rows keep a view far past the window after the group was let go where it lifted")

        try Look.lift(list)
        defer { Look.end(list) }
        let second = Look.reached(list)
        #expect(second.map(\.key) == first.map(\.key), "the second lift's look reaches \(second.count) rows, the first reached \(first.count)")
        var afar = 0
        for row in second {
            let view = try #require(list.rowViews[row.key], "\(row.key) is in the window at the second lift and has no view")
            #expect(view.key == row.key && view.superview === list && !view.isHidden, "\(row.key)'s view does not show in the list")
            #expect(view.frame == places[row.key], "\(row.key)'s view is at \(view.frame) at the second lift, the first lift had it at \(String(describing: places[row.key]))")
            if Self.carried(view) > list.visibleRect.height { afar += 1 }
        }
        print("LIFT-FAR-ROWS entered=\(entered.count) views left far by the drop in place=\(left.count) "
            + "rows on a spring from past the window at the second lift=\(afar)")
        #expect(afar == 0, "\(afar) rows of the second lift's look are drawn from past the window: their slots are empty until the spring brings them")
    }

    /// A group unfolded a moment before the lift: the rows under it went back under the window with their views, and
    /// no card lands to park them. The look puts each at its slot.
    @Test(.enabled("needs an awake display and animations on: with none every row is put at its slot anyway") {
        await SidebarInsertWhileDisplayAsleepTests.animatesHere()
    })
    func aLiftAfterTheGroupUnfoldedPutsTheRowsUnderItAtTheirSlots() throws {
        let (sidebar, window) = Look.make(members: 40, under: 80)
        defer { window.close() }
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let list = sidebar.list
        try Self.fold(sidebar, true) // the rows under the group come into the window
        try Self.fold(sidebar, false) // and go back under it
        let kept = Set(Self.far(list))
        try #require(kept.count >= 8, "the unfold left \(kept.count) row views far past the window")
        try Look.lift(list)
        defer { Look.end(list) }
        let back = Look.reached(list).filter { kept.contains($0.key) }
        try #require(back.count >= 8, "the lift brought only \(back.count) of those rows into the window")
        var afar = 0
        for row in back {
            let view = try #require(list.rowViews[row.key], "\(row.key) is in the window and has no view")
            #expect(view.frame == list.drawnFrame(for: row), "\(row.key)'s view is at \(view.frame), its slot is \(list.drawnFrame(for: row))")
            #expect(view.alphaValue == 1 && !view.isHidden, "\(row.key)'s view is not whole")
            if Self.carried(view) > 0.5 { afar += 1 }
        }
        print("LIFT-FAR-ROWS unfold: views left far=\(kept.count) back in the window at the lift=\(back.count) on a spring from afar=\(afar)")
        #expect(afar == 0, "\(afar) rows the lift brought back are drawn from where they stood, far past the window")
    }
}
