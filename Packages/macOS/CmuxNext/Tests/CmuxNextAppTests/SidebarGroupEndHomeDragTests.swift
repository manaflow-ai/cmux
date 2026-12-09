import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Whether the reducer library these tests link reads a drag's own place at a group's end (`Geometry::home`,
/// `sidebar_drag_geometry.rs`). A test tree may link a library built before it, which ignores the field; these tests
/// then say nothing, and are skipped rather than failed. Nonisolated: `@Suite(.enabled(if:))` reads it from a
/// Sendable closure, off the suite's main actor.
nonisolated enum SidebarGroupEndHomeRule {
    /// One question only the rule answers this way: the row lifted from right under a group, its card's top a point
    /// over the group's last member, is still asked at that member's bottom edge ("after the group"); without the
    /// rule it is asked on the member ("last in the group").
    static let isLinked: Bool = {
        let frame = { (y: CGFloat) in CGRect(x: 0, y: y, width: 240, height: 20) }
        var geometry = SidebarDragGeometry(slots: [
            .init(key: "g", item: "g", section: "s", frame: frame(0), kind: .group),
            .init(key: "m", item: "m", section: "s", parent: "g", frame: frame(24), kind: .row),
            .init(key: "w", item: "w", section: "s", frame: frame(48), kind: .row),
        ], acceptance: [:])
        geometry.outline = (SidebarIndent(step: 12), 0, 240)
        let under = SidebarDocTarget(section: "s", after: "g")
        geometry.home = under
        return geometry.edgeY(top: 43, bottom: 63, x: 100, movingUp: true, gapY: 48, gapHeight: 24, current: under, reversing: false) == 44
    }()
}

/// A row drag at the end of an open group that comes back to where it began, through the path the app uses (the
/// sidebar document's drag): the drag names its rows' own place to the drop rule (`SidebarListView.holdOrigin`,
/// `SidebarDocDragGeometry.home`), and a card back over that place reads it.
/// Driven in a running copy, 2026-12-08: the row under a group, dragged up into the group and brought back to the
/// point it was pressed at, still read "last in the group", and a release there made it a member.
/// The list is `SidebarGroupEndOwnPlaceDragTests`': loose `w1`, group `g` (`m1`, `m2`, `m3`), loose `w2`, `w3`.
@MainActor @Suite(.serialized, .closesItsWindows,
                  .enabled(if: SidebarGroupEndHomeRule.isLinked, "the linked reducer library does not read a drag's own place: build it from this source"))
struct SidebarGroupEndHomeDragTests {
    typealias Own = SidebarGroupEndOwnPlaceDragTests

    /// Last in the group for the row from under it: after `m3`, in `g`.
    static let joined = SidebarDocTarget(section: Own.section, parent: "g", after: "w_m3")

    /// How far up the row under the group has travelled when it has joined under every rule this suite may link: the
    /// spacing between two rows and a quarter of the group's last member. The rule joins it with a sixth of that
    /// member under the card (`JOIN_OVERLAP`, `sidebar_drag_geometry.rs`); a library built before that joins it with
    /// a quarter.
    static func joins(_ list: SidebarListView) throws -> (start: NSPoint, distance: CGFloat) {
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("w2"))))
        return (NSPoint(x: 120, y: row.y + row.height / 2), list.displayed.rowSpacing + row.height / 4)
    }

    /// How far up the same row travels and is still under the group, under every rule this suite may link: the
    /// spacing and a sixth of the last member, less two points.
    static func short(_ list: SidebarListView) throws -> CGFloat {
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("w2"))))
        return list.displayed.rowSpacing + row.height / 6 - 2
    }

    /// The way back along `path` (offsets from the press point), ending on the press point.
    static func back(along path: [CGPoint]) -> [CGPoint] {
        var back: [CGPoint] = Array(path.dropLast().reversed())
        back.append(CGPoint.zero)
        return back
    }

    /// The row right under the group, moved up short of a sixth of the last member: it stays under the group, and
    /// a release sends nothing. It joined at the first point its top was over the member.
    @Test func theRowUnderAGroupMovedUpShortOfASixthOfTheLastMemberStaysUnderIt() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let short = try Self.short(list)
        try Own.press(list, "w2", then: Own.down(-short))
        let target = try #require(list.drag?.docTarget, "the drag holds no place")
        #expect(target.parent == nil, "after \(short) pt up: \(target)")
        Own.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }

    /// With a quarter of the last member under the card and two points more it is the group's last member, and a
    /// release there sends that move.
    @Test func theRowUnderAGroupJoinsItWithAQuarterOfTheLastMemberUnderTheCard() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let past = try Self.joins(list).distance + 2
        try Own.press(list, "w2", then: Own.down(-past))
        #expect(list.drag?.docTarget == Self.joined, "after \(past) pt up: \(String(describing: list.drag?.docTarget))")
        Own.drop(list)
        #expect(drops.targets.count == 1 && drops.targets.first?.parent == "g", "drops: \(drops.targets)")
    }

    /// That drag: up into the group, then back to the point it was pressed at. It is under the group again, and a
    /// release there sends nothing.
    @Test func theRowUnderAGroupBroughtBackToWhereItWasPressedIsUnderItAgain() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let (start, distance) = try Self.joins(list)
        let up = Own.down(-(distance + 4))
        try Own.press(list, "w2", then: up)
        #expect(list.drag?.docTarget == Self.joined, "at the turn: \(String(describing: list.drag?.docTarget))")
        Own.move(list, from: start, to: Self.back(along: up))
        let target = try #require(list.drag?.docTarget, "the drag holds no place")
        #expect(target.parent == nil, "back where it was pressed: \(target)")
        Own.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }

    /// The mirror: the group's last member, dragged down until it is after the group and brought back to the point
    /// it was pressed at, is the last member again, and a release there sends nothing.
    @Test func theLastMemberBroughtBackToWhereItWasPressedIsTheLastMemberAgain() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("m3"))))
        let start = NSPoint(x: 120, y: row.y + row.height / 2)
        let down = Own.down(row.height / 2 + list.displayed.rowSpacing + 4)
        try Own.press(list, "m3", then: down)
        let out = try #require(list.drag?.docTarget, "the drag holds no place")
        #expect(out.parent == nil, "at the turn: \(out)")
        Own.move(list, from: start, to: Self.back(along: down))
        #expect(list.drag?.docTarget == Own.lastInGroup, "back where it was pressed: \(String(describing: list.drag?.docTarget))")
        Own.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }

    /// The rows change under the held drag (another session adds, closes or moves a row): the list drops the drag's
    /// hit geometry and makes it again at the next move (`SidebarListView.reload`). The row from under the group,
    /// up into it and back to the point it was pressed at, is under it again, and a release there sends nothing.
    /// Seen with sessions running, 2026-12-08: the geometry made again did not know the rows' own place
    /// (`SidebarListView.keepHome`), so the row stayed "last in the group" all the way back and a release moved it.
    @Test func theRowUnderAGroupComesBackUnderItWhenTheRowsChangedUnderTheDrag() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let (start, distance) = try Self.joins(list)
        let up = Own.down(-(distance + 4))
        try Own.press(list, "w2", then: up)
        #expect(list.drag?.docTarget == Self.joined, "at the turn: \(String(describing: list.drag?.docTarget))")
        list.drag?.docGeometry = nil // what a reload does when the rows changed under the held drag
        Own.move(list, from: start, to: Self.back(along: up))
        let target = try #require(list.drag?.docTarget, "the drag holds no place")
        #expect(target.parent == nil, "back where it was pressed: \(target)")
        Own.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }

    /// The mirror, the same way: the group's last member, out after the group and back to the point it was pressed
    /// at with the geometry made again on the way, is the last member again, and a release there sends nothing.
    @Test func theLastMemberComesBackLastWhenTheRowsChangedUnderTheDrag() throws {
        let drops = Own.Drops()
        let (list, window) = Own.list(drops)
        defer { window.close() }
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("m3"))))
        let start = NSPoint(x: 120, y: row.y + row.height / 2)
        let down = Own.down(row.height / 2 + list.displayed.rowSpacing + 4)
        try Own.press(list, "m3", then: down)
        #expect(list.drag?.docTarget?.parent == nil, "at the turn: \(String(describing: list.drag?.docTarget))")
        list.drag?.docGeometry = nil // what a reload does when the rows changed under the held drag
        Own.move(list, from: start, to: Self.back(along: down))
        #expect(list.drag?.docTarget == Own.lastInGroup, "back where it was pressed: \(String(describing: list.drag?.docTarget))")
        Own.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }
}
