import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Whether the reducer library these tests link has the rule for a group's end (`Geometry::edge_y`,
/// `sidebar_drag_geometry.rs`). A test tree may link a library built before it; these tests then say nothing, and
/// are skipped rather than failed. Nonisolated: `@Suite(.enabled(if:))` reads it from a Sendable closure, off the
/// suite's main actor.
nonisolated enum SidebarGroupEndRule {
    /// One question only the rule answers this way: a card that comes down onto the row under a group in one move,
    /// its centre still over the place under the group's last member, is asked on that member ("last in the
    /// group"); the row rule alone asks at the card's bottom edge.
    static let isLinked: Bool = {
        let frame = { (y: CGFloat) in CGRect(x: 0, y: y, width: 240, height: 20) }
        var geometry = SidebarDragGeometry(slots: [
            .init(key: "g", item: "g", section: "s", frame: frame(0), kind: .group),
            .init(key: "m", item: "m", section: "s", parent: "g", frame: frame(24), kind: .row),
            .init(key: "w", item: "w", section: "s", frame: frame(48), kind: .row),
        ], acceptance: [:])
        geometry.outline = (SidebarIndent(step: 12), 0, 240)
        let above = SidebarDocTarget(section: "s", before: "g")
        return geometry.edgeY(top: 40, bottom: 60, x: 100, movingUp: false, gapY: nil, gapHeight: 0, current: above, reversing: false) == 43
    }()
}

/// A row drag at the end of an open group, through the path the app uses (the sidebar document's drag): the drag
/// holds its own place from its first move (`SidebarListView.holdOrigin`).
/// User, 2026-12-08: the boundary between the end of a group and the row after it "lets you go in the workspace
/// group at the end of it or after the workspace group". A real list: loose `w1`, group `g` (`m1`, `m2`, `m3`),
/// loose `w2`, `w3`.
@MainActor @Suite(.serialized, .closesItsWindows,
                  .enabled(if: SidebarGroupEndRule.isLinked, "the linked reducer library has no group-end rule: build it from this source"))
struct SidebarGroupEndOwnPlaceDragTests {
    static let section = "sec"
    /// Last in the group: after `m2`, in `g`.
    static let lastInGroup = SidebarDocTarget(section: section, parent: "g", after: "w_m2")

    final class Drops {
        var targets: [SidebarDocTarget] = []
    }

    static func list(_ drops: Drops) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ws = { (id: String) in SidebarWorkspace(id: WorkspaceID(id), title: id) }
        let model = SidebarModel(sections: [
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(ws("w1")),
                .group(SidebarGroup(id: GroupID("g"), name: "Group", color: .purple, workspaces: [ws("m1"), ws("m2"), ws("m3")])),
                .workspace(ws("w2")), .workspace(ws("w3")),
            ]),
        ], activeWorkspaceID: WorkspaceID("w1"))
        // A group's document id is its own id, as in the app (`SidebarDocMachines.drag`).
        let section = Self.section
        model.docDrag = SidebarDocDrag(item: { key in
            switch key {
            case let .workspace(id): "w_\(id.rawValue)"
            case let .group(group): group.rawValue
            default: nil
            }
        }, section: { _ in section }, begin: { _ in [:] }, drop: { [drops] _, target in drops.targets.append(target) })
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        return (list, window)
    }

    /// Presses workspace `id`'s row at `x`, lifts it, then moves the pointer to each of `offsets` from the press.
    static func press(_ list: SidebarListView, _ id: String, x: CGFloat = 120, then offsets: [CGPoint]) throws {
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID(id))))
        let start = NSPoint(x: x, y: row.y + row.height / 2)
        list.press = SidebarPress(key: row.key, point: start)
        list.beginDrag(try #require(list.press))
        _ = try #require(list.drag, "the row did not lift")
        move(list, from: start, to: offsets)
    }

    static func move(_ list: SidebarListView, from start: NSPoint, to offsets: [CGPoint]) {
        for offset in offsets {
            list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x + offset.x, y: start.y + offset.y), to: nil))
        }
    }

    static func drop(_ list: SidebarListView) {
        list.finishDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
    }

    static func down(_ distance: CGFloat) -> [CGPoint] {
        stride(from: 1, through: abs(distance), by: 1).map { CGPoint(x: 0, y: distance < 0 ? -$0 : $0) }
    }

    /// The group's last member, moved down by three points: still its last member, and a release sends nothing.
    @Test func theLastMemberMovedAHairDownStaysTheLastMember() throws {
        let drops = Drops()
        let (list, window) = Self.list(drops)
        defer { window.close() }
        try Self.press(list, "m3", then: Self.down(3))
        #expect(list.drag?.docTarget == Self.lastInGroup, "target: \(String(describing: list.drag?.docTarget))")
        Self.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }

    /// The same, moved up by three points.
    @Test func theLastMemberMovedAHairUpStaysTheLastMember() throws {
        let drops = Drops()
        let (list, window) = Self.list(drops)
        defer { window.close() }
        try Self.press(list, "m3", then: Self.down(-3))
        #expect(list.drag?.docTarget == Self.lastInGroup, "target: \(String(describing: list.drag?.docTarget))")
        Self.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }

    /// The row right under the group, moved down by three points: it stays out of the group.
    @Test func theRowUnderAGroupMovedAHairDownStaysUnderIt() throws {
        let drops = Drops()
        let (list, window) = Self.list(drops)
        defer { window.close() }
        try Self.press(list, "w2", then: Self.down(3))
        let target = try #require(list.drag?.docTarget, "the drag holds no place")
        #expect(target.parent == nil, "target: \(target)")
        Self.drop(list)
        #expect(drops.targets.isEmpty, "drops: \(drops.targets)")
    }

    /// The last member leaves its group once its centre is past the gap: half a row and the spacing from rest.
    @Test func theLastMemberLeavesItsGroupOnceItsCentreIsPastTheGap() throws {
        let drops = Drops()
        let (list, window) = Self.list(drops)
        defer { window.close() }
        let row = try #require(list.displayed.row(for: .workspace(WorkspaceID("m3"))))
        let stays = row.height / 2 + list.displayed.rowSpacing - 2
        try Self.press(list, "m3", then: Self.down(stays))
        #expect(list.drag?.docTarget == Self.lastInGroup, "after \(stays) pt: \(String(describing: list.drag?.docTarget))")
        let start = NSPoint(x: 120, y: row.y + row.height / 2)
        Self.move(list, from: start, to: [CGPoint(x: 0, y: stays + 2), CGPoint(x: 0, y: stays + 4)])
        let target = try #require(list.drag?.docTarget, "the drag holds no place")
        #expect(target.parent == nil, "after \(stays + 4) pt: \(target)")
        Self.drop(list)
        #expect(drops.targets.count == 1 && drops.targets.first?.parent == nil, "drops: \(drops.targets)")
    }
}
