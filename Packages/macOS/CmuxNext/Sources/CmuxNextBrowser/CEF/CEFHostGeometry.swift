import AppKit

/// Everything the fork's page tracker works a page's placement out from on a
/// geometry update (`CmuxParentViewTracker -update`): the host view's rect on
/// screen, the part of it its ancestors leave visible, the clip shape's inputs
/// and the occlusion holes. Two equal values place, clip and mask the page
/// window the same way, so a page update request that finds the value the
/// fork last read has nothing to tell the fork (`CEFHostView.pagesNeedUpdate`).
nonisolated struct CEFHostGeometry: Equatable, Sendable {
    /// The host view's bounds on screen (the page window's frame).
    var screenRect: CGRect
    /// The part of the host its clipping ancestors leave visible, in window
    /// coordinates (the fork's `-visibleRectInWindow`).
    var visibleInWindow: CGRect
    /// The clip shape's inputs (`CEFClipShape.Inputs`).
    var clip: CEFClipShape.Inputs
    /// The host's own occlusion rects (find bar, prompt bar).
    var occlusion: [CGRect]
    /// The window's interactive overlays and occluders over the host
    /// (`BrowserWindowOcclusionProviding`), in the host's coordinates: a divider
    /// line moving elsewhere in the window changes nothing here.
    var windowOcclusion: [CGRect]
    var backingScale: CGFloat
    var hidden: Bool

    /// `view`'s geometry now. Counts itself (`geometryBuilds`); the clip memo
    /// counts the fork's reads. When `placement` was already built in this turn
    /// (`CEFHostView.pagesNeedUpdate`), reuses its window rect, scale, hidden state,
    /// and pre-filtered window occluders instead of scanning them again.
    @MainActor
    init(of view: CEFHostView, placement: CEFHostView.PlacementKey? = nil) {
        CEFHostView.trackerStats.geometryBuilds += 1
        let window = view.window
        let bounds = view.bounds
        let inWindow = placement?.inWindow ?? view.convert(bounds, to: nil)
        screenRect = window?.convertToScreen(inWindow) ?? inWindow
        let walked = CEFClipShape.walk(around: view, visibleInWindow: inWindow)
        visibleInWindow = walked.visibleInWindow
        clip = CEFClipShape.Inputs(bounds: bounds, clips: walked.clips, cutouts: walked.cutouts,
                                   roundedHoles: placement?.rounded ?? view.roundedOcclusions)
        occlusion = placement?.occlusion ?? view.occlusionRects
        let sourceOccluders = placement?.windowOcclusion
            ?? (window as? any BrowserWindowOcclusionProviding)?.browserOcclusionRectsInWindow
            ?? []
        windowOcclusion = sourceOccluders.compactMap { rect in
            let local = view.convert(rect, from: nil).intersection(bounds)
            return local.isNull || local.isEmpty ? nil : local
        }
        backingScale = placement?.scale ?? window?.backingScaleFactor ?? 0
        hidden = placement?.hidden ?? view.isHiddenOrHasHiddenAncestor
    }
}
