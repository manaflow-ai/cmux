import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A workspace pinned into the Pinned block appears at its slot and fades in (`SidebarRegionEnterMotion`); no part of
/// it travels across the row. Lawrence 2026-12-01: "pin animation is bad, esp how it goes from right to left like the
/// pin icon". The new tile's frame was written inside the block's `.move` spring, where AppKit animates even a plain
/// frame write (implicit animation is on in `NSAnimationContext.animate`), so the tile grew from (0, 0, 0, 0), the
/// block's top-left corner, across the row and down into its slot (d642f5ccb58c, b219f6d12d85).
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarPinEnterMotionTests {
    typealias Fixture = SidebarPinnedTileStatusInPlaceTests

    /// The slot the Pinned block's own layout gives `id`.
    static func slot(_ id: LayoutItemID, in region: SidebarRegionView) -> CGRect? {
        region.layoutResult.rows.first { row in
            switch row.kind {
            case let .item(item, _), let .tile(item, _), let .chip(item, _): item == id
            default: false
            }
        }?.frame
    }

    @Test func aPinnedWorkspaceAppearsAtItsSlotAndOnlyFadesIn() throws {
        try #require(Motion.sidebar.animatesMovement(in: nil), "sidebar motion is off on this host: the pin would not animate")
        let (_, sidebar) = Fixture.sidebar()
        let region = try #require(Fixture.blockRow(sidebar)?.region, "the fixture's list draws no pinned block")
        var content = try #require(region.content, "the pinned block shows no content")
        try #require(region.itemView(Fixture.other.id) == nil, "fixture: Other is pinned before the pin")

        // Pin Other, as Pin Workspace does: the Pinned block gains its tile, shown animated, the call the list makes for
        // a block in an animated change (`SidebarBlockRowView.show`).
        let pinned = try #require(content.sections.firstIndex { $0.id == LayoutSectionID(Fixture.pinnedID) }, "no Pinned section")
        content.sections[pinned].items.append(Fixture.other)
        content.infos[Fixture.other.id] = Fixture.info("Other", workspace: "other")
        region.show(content, width: region.frame.width, animated: true)

        let tile = try #require(region.itemView(Fixture.other.id), "the pinned workspace draws no tile")
        let target = try #require(Self.slot(Fixture.other.id, in: region), "the block's layout has no slot for the tile")
        // At its slot in the same turn: nothing draws it at another x, width or y while it settles.
        #expect(tile.frame == target, "the new tile starts at \(tile.frame), not at its slot \(target): it travels into place")
        let layer = try #require(tile.layer)
        let moves = (layer.animationKeys() ?? []).filter { ["position", "bounds", "frame", "frameOrigin", "frameSize"].contains($0) }
        #expect(moves.isEmpty, "the new tile's geometry animates (\(moves)): it slides or grows into its slot")
        // Its one animation is the shared entrance: opacity from 0 on the fade token every pin uses.
        let fade = try #require(layer.animation(forKey: SidebarRegionEnterMotion.opacityKey) as? CABasicAnimation,
                                "the new tile does not fade in")
        #expect(SidebarRegionEnterMotion.fade == .fadeIn)
        #expect(abs(fade.duration - Motion.sidebar.duration(SidebarRegionEnterMotion.fade)) < 0.0001,
                "the tile fades over \(fade.duration) s, not the shared pin fade's \(Motion.sidebar.duration(SidebarRegionEnterMotion.fade)) s")
        #expect((fade.fromValue as? NSNumber)?.floatValue == 0)
        #expect(fade.duration <= 0.2, "a pin's entrance takes \(fade.duration) s; it must feel immediate")
    }

    /// The geometry animations on `layer` (by key path): a move, a slide or a growth.
    static func geometry(_ layer: CALayer) -> [String] {
        (layer.animationKeys() ?? []).filter { key in
            let path = (layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath ?? key
            return ["position", "bounds", "bounds.size", "bounds.origin", "frame", "frameOrigin", "frameSize"].contains(path)
        }
    }

    /// The fixture's list sections with `listed` workspaces first in the machine list, as Unpin Workspace lists them.
    static func sections(listing listed: [String], dropping dropped: Set<String> = []) -> [SidebarSection] {
        var sections = Fixture.sections(Fixture.pinned([]))
        if let machine = sections.firstIndex(where: { if case .machine = $0.kind { true } else { false } }) {
            sections[machine].nodes.removeAll { if case let .workspace(row) = $0 { dropped.contains(row.id.rawValue) } else { false } }
            sections[machine].nodes.insert(contentsOf: listed.map { .workspace(SidebarWorkspace(id: WorkspaceID($0), title: $0)) }, at: 0)
        }
        return sections
    }

    /// Unpin Workspace: the pinned tile goes and the workspace's row stands at its slot in the list and fades in on the
    /// same short ease-out a pin's tile does. Before, the list took it for a new workspace: with the new-workspace motion
    /// off (the default) the whole change snapped, and with it on the row opened from an empty slot on the `.move` spring.
    @Test func anUnpinnedWorkspaceStandsAtItsSlotInTheListAndOnlyFadesIn() throws {
        try #require(Motion.sidebar.animatesMovement(in: nil), "sidebar motion is off on this host: the unpin would not animate")
        let (model, sidebar) = Fixture.sidebar()
        try #require(Fixture.pinView(sidebar) != nil, "fixture: Ticker is not pinned")
        let key = SidebarRowKey.workspace(WorkspaceID("ticker"))
        try #require(sidebar.list.rowViews[key] == nil, "fixture: Ticker is listed while pinned")

        model.noteUserIntent()
        model.layout = SidebarLayoutDocument(sections: [Fixture.top, Fixture.pinned([])])
        model.sections = Self.sections(listing: ["ticker"])
        Fixture.show(sidebar)

        #expect(Fixture.pinView(sidebar) == nil, "the unpinned tile still draws")
        let view = try #require(sidebar.list.rowViews[key], "the unpinned workspace draws no row")
        let row = try #require(sidebar.list.displayed.row(for: key), "the list lays out no row for the unpinned workspace")
        #expect(view.opens == 0, "the unpinned row opens from an empty slot (opens \(view.opens)): it grows into place")
        #expect(view.frame == sidebar.list.drawnFrame(for: row), "the unpinned row starts at \(view.frame), not at its slot")
        let layer = try #require(view.layer)
        #expect(Self.geometry(layer).isEmpty, "the unpinned row's geometry animates (\(Self.geometry(layer))): it travels into place")
        let fade = try #require(layer.animation(forKey: SidebarRegionEnterMotion.opacityKey) as? CABasicAnimation,
                                "the unpinned row does not fade in (animation keys: \(layer.animationKeys() ?? []))")
        #expect(!(fade is CASpringAnimation), "the unpinned row fades on a spring, not on the pin's ease-out")
        #expect(abs(fade.duration - Motion.sidebar.duration(SidebarRegionEnterMotion.fade)) < 0.0001,
                "the row fades over \(fade.duration) s, not the shared pin fade's \(Motion.sidebar.duration(SidebarRegionEnterMotion.fade)) s")
        #expect((fade.fromValue as? NSNumber)?.floatValue == 0)
    }

    /// A row that stands at its slot (the unpin's entrance, also the path a Cmd-N's row took in a session whose top
    /// sections hold it) and is the person's own (selected, following their request) shows whole in the change's own
    /// turn, with no fade (cmdn-instant: TRY-CMDN-6 still faded the Cmd-N row in here, after the opening path's fix).
    @Test func thePersonsSelectedRowThatStandsAtItsSlotShowsWholeWithNoFade() throws {
        try #require(Motion.sidebar.animatesMovement(in: nil), "sidebar motion is off on this host: the row would not animate")
        let (model, sidebar) = Fixture.sidebar()
        let key = SidebarRowKey.workspace(WorkspaceID("ticker"))
        try #require(sidebar.list.rowViews[key] == nil, "fixture: Ticker is listed while pinned")

        model.noteUserIntent()
        model.layout = SidebarLayoutDocument(sections: [Fixture.top, Fixture.pinned([])])
        model.sections = Self.sections(listing: ["ticker"])
        model.activeWorkspaceID = WorkspaceID("ticker")
        Fixture.show(sidebar)

        let view = try #require(sidebar.list.rowViews[key], "the workspace draws no row")
        let row = try #require(sidebar.list.displayed.row(for: key), "the list lays out no row for the workspace")
        #expect(view.frame == sidebar.list.drawnFrame(for: row), "the row starts at \(view.frame), not at its slot")
        let layer = try #require(view.layer)
        #expect(view.alphaValue == 1)
        #expect(layer.animation(forKey: SidebarRegionEnterMotion.opacityKey) == nil,
                "the person's own row still fades in (animation keys: \(layer.animationKeys() ?? []))")
    }

    /// Pin Workspace from the list: the row goes at once while its tile fades in in the block, as the unpin above in
    /// reverse; no row of it closes its slot under the tile's fade.
    @Test func aPinnedWorkspacesRowGoesAtOnceWhileItsTileFadesIn() throws {
        try #require(Motion.sidebar.animatesMovement(in: nil), "sidebar motion is off on this host: the pin would not animate")
        let (model, sidebar) = Fixture.sidebar()
        let key = SidebarRowKey.workspace(WorkspaceID("ws-0"))
        let row = try #require(sidebar.list.rowViews[key], "fixture: Workspace 0 draws no row")

        model.noteUserIntent()
        let item = LayoutItem(id: LayoutItemID("itm_ws0"), ref: .workspace("local:ws-0"))
        model.itemInfo[item.id] = Fixture.info("Workspace 0", workspace: "ws-0")
        model.layout = SidebarLayoutDocument(sections: [Fixture.top, Fixture.pinned([Fixture.pin, item])])
        model.sections = Self.sections(listing: [], dropping: ["ws-0"])
        Fixture.show(sidebar)

        #expect(sidebar.list.rowViews[key] == nil, "the pinned workspace is still listed")
        #expect(row.closingEnd == nil, "the pinned workspace's row closes its slot on the spring while its tile fades in")
        let tile = try #require(sidebar.list.blockRegions.lazy.compactMap { $0.itemView(item.id) }.first, "the pinned workspace draws no tile")
        let layer = try #require(tile.layer)
        #expect(Self.geometry(layer).isEmpty, "the new tile's geometry animates (\(Self.geometry(layer)))")
        let fade = try #require(layer.animation(forKey: SidebarRegionEnterMotion.opacityKey) as? CABasicAnimation, "the new tile does not fade in")
        #expect(!(fade is CASpringAnimation))
        #expect(abs(fade.duration - Motion.sidebar.duration(SidebarRegionEnterMotion.fade)) < 0.0001)
    }
}
