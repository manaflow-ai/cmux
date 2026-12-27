public import CmuxNextDesign
public import CoreGraphics

/// Pure target-host and layout-sync geometry for pane tab swaps, factored into `CmuxNextLayout` so
/// `PaneContentView` installs every tab kind at its exact final bounds without ±stripHeight resizes
/// and skips redundant layout passes on same-geometry warm switches.
public nonisolated enum PaneSwapTargetGeometry {
    /// Target `contentHost` rect for a view whose `fillsPane` state is known (`nil` defers to `hostBounds`).
    public static func expectedHostRect(
        paneBounds: CGRect,
        isHolding: Bool,
        fillsPane: Bool?,
        hidesStrip: Bool,
        barOnBottom: Bool,
        verticalTabWidth: CGFloat,
        stripHeight: CGFloat,
        chromeMetrics: PaneChromeMetrics,
        scale: CGFloat
    ) -> CGRect? {
        guard paneBounds.width >= 1, paneBounds.height >= 1, !isHolding, let fillsPane else { return nil }
        let chrome = PaneTargetGeometry.PaneChrome(
            hidesStrip: hidesStrip,
            barOnBottom: barOnBottom,
            verticalTabWidth: verticalTabWidth,
            fillsPane: fillsPane,
            stripHeightOverride: stripHeight
        )
        return PaneTargetGeometry.contentHostRect(in: paneBounds, chrome: chrome, chromeMetrics: chromeMetrics, scale: scale)
    }

    /// Whether a tab swap requires `PaneContentView.layout()`, and whether `contentHost.frame` must sync immediately.
    public static func swapLayoutDecision(
        currentHostFrame: CGRect,
        expectedHostFrame: CGRect?,
        viewFrame: CGRect?,
        currentHostBounds: CGRect,
        chromeInvolvesRowSharing: Bool,
        chromeInvolvesToolbarEdge: Bool,
        chromeInvolvesRowField: Bool,
        hasActiveHoldOrCover: Bool
    ) -> (needsLayout: Bool, syncNow: Bool) {
        let hostNeedsChange = expectedHostFrame.map { currentHostFrame != $0 } ?? false
        let needsLayout = hostNeedsChange
            || chromeInvolvesRowSharing
            || chromeInvolvesToolbarEdge
            || chromeInvolvesRowField
            || hasActiveHoldOrCover
            || (viewFrame != nil && viewFrame != currentHostBounds)
        return (needsLayout, hostNeedsChange)
    }
}
