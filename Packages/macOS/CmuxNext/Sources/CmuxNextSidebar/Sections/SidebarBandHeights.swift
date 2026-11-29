public import CmuxNextDesign
public import CoreGraphics

/// How tall the pinned bands are (settings `sidebar.topBandMaxShare`,
/// `sidebar.bottomBandMaxShare`, `sidebar.pinnedBandsScroll`).
public nonisolated enum SidebarBandHeights {
    /// Heights of the bands above and below the list in `available` points, from the Rust op `sidebar_band_heights`
    /// (cmux-layout-reducer `sidebar_region_layout.rs`): with scrolling on each band stops at its share, the two leave
    /// the list `minimumList`, and each keeps at least `bandFloor` of its content. Each band's capped height when the
    /// bridge refuses the request.
    public static func resolve(above: SidebarRegionLayout, below: SidebarRegionLayout, available: CGFloat,
                               preferences p: SidebarSectionsPreferences, minimumList: CGFloat,
                               bandFloor: CGFloat = 0) -> (above: CGFloat, below: CGFloat) {
        let request = RustSidebarRegion.BandHeights(
            aboveCapped: above.cappedHeight, belowCapped: below.cappedHeight, available: available,
            pinnedBandsScroll: p.pinnedBandsScroll, topBandMaxShare: Double(p.topBandMaxShare),
            bottomBandMaxShare: Double(p.bottomBandMaxShare), minimumList: minimumList, bandFloor: bandFloor)
        guard let h = RustSidebarClient.call(RustSidebarRegion.heightsOp, request, as: RustSidebarRegion.Heights.self)
        else { return (above.cappedHeight, below.cappedHeight) }
        return (h.above, h.below)
    }
}
