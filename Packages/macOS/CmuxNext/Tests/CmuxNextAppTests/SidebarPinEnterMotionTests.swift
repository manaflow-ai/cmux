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
}
