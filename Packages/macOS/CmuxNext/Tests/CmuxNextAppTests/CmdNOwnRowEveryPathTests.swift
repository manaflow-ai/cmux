import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

/// The person's own Cmd-N row is never faded in, whichever path places it. Fixing one placement path at a time left
/// the row fading on another, also while the selection had not reached the new row yet. Every path that places a new
/// workspace row or tile is driven here with the person's request noted (`noteRequested`, as Cmd-N does), with the
/// selection on the row and still elsewhere; a row nobody asked for still fades in.
@MainActor @Suite(.serialized, .closesItsWindows)
struct CmdNOwnRowEveryPathTests {
    typealias Fixture = SidebarPinnedTileStatusInPlaceTests
    typealias Pins = SidebarPinEnterMotionTests

    enum Path: String, CaseIterable, Sendable {
        /// A new row that opens its slot under the shipped snap insert motion.
        case opensSnap
        /// A new row that grows its slot (nudge insert motion).
        case opensNudge
        /// A row that stands at its slot and fades in there (the unpin's entrance; Cmd-N rows the top sections hold).
        case standsAtSlot
        /// An adopting reload (a drop's or the model's rows taken over): new rows fade in at their slots.
        case adopt
        /// A pinned block's new tile (`SidebarRegionEnterMotion` in the block's region).
        case pinnedTile
    }

    static let newID = "new-1"

    /// Shows the fixture's sidebar with the person's Cmd-N of `newID` placed by `path`; returns the new row's or
    /// tile's view. `selected`: the selection is on it already; otherwise it lags behind (still nil).
    private static func place(_ path: Path, requested: Bool, selected: Bool) throws -> (NSView, restore: () -> Void) {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        TunableStore.shared.set(SidebarInsertMotion.tunable.key, .choice((path == .opensNudge ? SidebarInsertMotion.nudge : .snap).rawValue))
        let kinds = DesignSettings.shared.enabledAnimations
        DesignSettings.shared.enabledAnimations.insert(.newWorkspace)
        let restore = {
            DesignSettings.shared.enabledAnimations = kinds
            TunableStore.shared.set(SidebarInsertMotion.tunable.key, nil)
        }
        let (model, sidebar) = Fixture.sidebar()
        let id = path == .standsAtSlot ? "ticker" : newID
        model.noteUserIntent()
        if requested { model.noteRequested(WorkspaceID(id)) }
        if selected { model.activeWorkspaceID = WorkspaceID(id) }
        switch path {
        case .opensSnap, .opensNudge:
            model.sections = Pins.sections(listing: [id])
            Fixture.show(sidebar)
        case .standsAtSlot:
            model.layout = SidebarLayoutDocument(sections: [Fixture.top, Fixture.pinned([])])
            model.sections = Pins.sections(listing: [id])
            Fixture.show(sidebar)
        case .adopt:
            model.sections = Pins.sections(listing: [id])
            sidebar.list.reload(animated: true, adopt: true, fromModel: true)
        case .pinnedTile:
            let item = LayoutItem(id: LayoutItemID("itm_new"), ref: .workspace("local:\(id)"))
            model.itemInfo[item.id] = Fixture.info("New", workspace: id)
            model.layout = SidebarLayoutDocument(sections: [Fixture.top, Fixture.pinned([Fixture.pin, item])])
            Fixture.show(sidebar)
            let tile = try #require(sidebar.list.blockRegions.lazy.compactMap { $0.itemView(item.id) }.first, "the new tile is not drawn")
            return (tile, restore)
        }
        let row = try #require(sidebar.list.rowViews[.workspace(WorkspaceID(id))], "\(path): the new row is not drawn")
        return (row, restore)
    }

    /// The opacity animations on `view`'s layer (by key path).
    static func fades(_ view: NSView) -> [String] {
        guard let layer = view.layer else { return [] }
        return (layer.animationKeys() ?? []).filter { (layer.animation(forKey: $0) as? CAPropertyAnimation)?.keyPath == "opacity" }
    }

    @Test(arguments: Path.allCases, [false, true])
    func thePersonsCmdNRowShowsWholeOnEveryPath(_ path: Path, selected: Bool) throws {
        try #require(Motion.sidebar.animatesMovement(in: nil), "sidebar motion is off on this host: nothing would fade")
        let (view, restore) = try Self.place(path, requested: true, selected: selected)
        defer { restore() }
        #expect(view.alphaValue == 1, "\(path), selected \(selected): the person's new row is at alpha \(view.alphaValue)")
        #expect(view.layer?.opacity == 1, "\(path), selected \(selected): its layer is not opaque")
        #expect(Self.fades(view).isEmpty, "\(path), selected \(selected): the person's new row fades in (\(Self.fades(view)))")
    }

    /// A new row nobody here asked for (an agent's, the CLI's: not requested, not selected) still fades in.
    @Test(arguments: [Path.opensSnap, .standsAtSlot, .pinnedTile])
    func aRowNobodyAskedForStillFadesIn(_ path: Path) throws {
        try #require(Motion.sidebar.animatesMovement(in: nil), "sidebar motion is off on this host: nothing would fade")
        let (view, restore) = try Self.place(path, requested: false, selected: false)
        defer { restore() }
        #expect(!Self.fades(view).isEmpty || view.alphaValue == 0, "\(path): a row nobody asked for shows whole at once")
    }
}
