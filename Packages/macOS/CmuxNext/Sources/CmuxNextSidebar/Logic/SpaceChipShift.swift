import CoreGraphics

/// Where the space strip's current-space chip sits while the sidebar's pages move (Lucas 2026-12-05: the dots
/// move with the swipe too). Between spaces it goes from the current dot toward the one beside, 1:1 with the
/// pages. Past the last space it goes toward the "+" as the pull fills, so the new space's dot comes in under it.
/// Past the first space it leans out with the band.
nonisolated enum SpaceChipShift {
    /// The chip's shift from the current dot, in points. `offset`: the pages' offset (`SpacePager.offset`);
    /// `fill`: the pull past the last space (0 to 1, `SpaceCreateCue`); `centers`: the slots' centers, the
    /// "+" last; `active`: the current space's index.
    static func shift(offset: CGFloat, fill: CGFloat, active: Int, centers: [CGFloat]) -> CGFloat {
        let spaces = centers.count - 1
        guard spaces > 0, (0..<spaces).contains(active) else { return 0 }
        let here = centers[active]
        if active == spaces - 1, fill > 0 { return min(fill, 1) * (centers[spaces] - here) }
        guard offset != 0 else { return 0 }
        let next = active + (offset > 0 ? 1 : -1)
        if (0..<spaces).contains(next) { return abs(offset) * (centers[next] - here) }
        // No dot there: the band's lean, one slot's pitch a page.
        let pitch = spaces > 1 ? abs(centers[1] - centers[0]) : abs(centers[spaces] - here)
        return offset * pitch
    }
}
