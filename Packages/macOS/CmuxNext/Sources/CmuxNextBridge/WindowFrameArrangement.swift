public import CmuxNextLayout
public import CoreGraphics

/// What a window's frame shows (plans/cmux-next/docked-workspace-DESIGN.md W5, `sidebar.multiView`): the stage's
/// workspace and the set sharing the stage, and where the shown workspace's view goes. `WindowController.arrangeOnScreen`
/// applies it; `WindowController.arrangedFrame(of:)` reads it before a workspace shows, so the incoming view is sized
/// beside an open Dock from its first frame (no full-width frame that then shifts aside). Pure.
public nonisolated struct WindowFrameArrangement: Sendable {
    /// The workspace the stage shows.
    public var stage: String?
    /// The `sidebar.multiView` set sharing the stage, nil for one workspace.
    public var set: WorkspaceViewSet?

    /// The arrangement for `shown` focused among `docks` (already pruned and revealed). `previous` is the stage
    /// before, `viewSet` the window's saved set; `multi` the `sidebar.multiView` toggle.
    public init(shown: String, docks: WindowDocks, previous: String?, recency: [String], listed: [String],
                viewSet: WorkspaceViewSet?, multi: Bool, alive: (String) -> Bool) {
        let stage = docks.isEmpty ? shown : docks.stage(focused: shown, previous: previous, recency: recency, listed: listed)
        self.stage = stage
        set = multi ? viewSet.flatMap { stage.map($0.contains) == true ? $0 : nil }?
            .pruned { $0 == stage || alive($0) }
            .flatMap { $0.ids.count > 1 ? $0 : nil } : nil
    }

    /// The frame (y up, in a host of `bounds`) the arrangement gives workspace `id`: its dock's, its share of the
    /// stage, or the stage beside the docks and a docked Chief `panel`; nil when nothing shares the area (it fills it).
    @MainActor public func frame(of id: String, docks: WindowDocks, panel: ChiefPanel?, in bounds: CGRect, gap: CGFloat,
                                 motion: RightDockMotion) -> CGRect? {
        guard set != nil || !docks.visible.isEmpty || panel != nil else { return nil }
        let area = panel.map { ChiefPanelView.stageArea(beside: $0, in: bounds.size, gap: gap) } ?? CGRect(origin: .zero, size: bounds.size)
        let placement = motion.placement(docks, geometry: WindowFrameGeometry(gap: gap), in: area)
        return placement.viewFrames(stageID: stage, stageFrames: set?.frames(in: placement.stage, gap: gap), hostHeight: bounds.height)
            .first { $0.id == id }?.frame
    }

    /// The workspaces that may be on screen beside the shown one, once each: Floating docks first (they are on top),
    /// then the `sidebar.multiView` set, the other docks and the stage's workspace. `docks` nil: window docks are off.
    public static func besideIDs(docks: WindowDocks?, stage: String?, viewSet: WorkspaceViewSet?) -> [String] {
        let visible = docks?.visible ?? []
        var ids = visible.filter { $0.mode == .overlay }.map(\.workspace) + (viewSet?.ids ?? [])
        ids += visible.filter { $0.mode != .overlay }.map(\.workspace)
        if docks != nil, let stage { ids.append(stage) }
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}
