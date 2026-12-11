import CoreGraphics

/// The spaces as pages side by side in dot order (R99). `offset` is in
/// pages: +1 shows the next space fully, -1 the previous one. A drag moves
/// the pages 1:1 with the fingers; past the first or last space it
/// rubber-bands. A release snaps by distance or velocity.
nonisolated struct SpacePager: Equatable, Sendable {
    /// How far past the end the band can ever show, in pages. Wide enough that the rows keep giving over the whole
    /// pull to the "+", so the pull stretches and never stops dead (Lucas 2026-12-05: "even more fluid").
    static let bandLimit: CGFloat = 0.3
    /// A flick faster than this (in pages per second) decides the release.
    static let flickVelocity: CGFloat = 1.5
    /// How far past an end the fingers can pull, in pages: past the last space's "+" threshold, so a pull can overshoot it.
    static let pullLimit: CGFloat = 1.9

    var index: Int
    var count: Int
    /// Where the fingers have taken the pages (unbanded), in pages.
    private(set) var raw: CGFloat = 0

    init(index: Int, count: Int) {
        self.index = index
        self.count = count
    }

    /// A pager whose pages show `offset` now: fingers that catch a glide take the pages where they are, not back at
    /// rest (Lucas 2026-12-05: "losing focus"). Past an end, the pull that shows that band.
    init(index: Int, count: Int, showing offset: CGFloat) {
        self.init(index: index, count: count)
        guard offset != 0 else { return }
        if neighbor(toward: offset) == nil {
            raw = (offset > 0 ? 1 : -1) * min(Self.unbanded(min(abs(offset), Self.bandLimit)), Self.pullLimit)
        } else {
            raw = min(max(offset, -1), 1)
        }
    }

    /// The offset the sidebar shows: `raw`, banded where no page is.
    var offset: CGFloat {
        guard raw != 0, neighbor(toward: raw) == nil else { return raw }
        let limit = Self.bandLimit, distance = abs(raw)
        return (raw > 0 ? 1 : -1) * limit * (1 - 1 / (distance / limit + 1))
    }

    /// The page beside the current one on the side the pages moved to.
    var neighbor: Int? { raw == 0 ? nil : neighbor(toward: raw) }

    private func neighbor(toward side: CGFloat) -> Int? {
        Self.neighbor(from: index, count: count, toward: side)
    }

    private static func neighbor(from index: Int, count: Int, toward side: CGFloat) -> Int? {
        let next = index + (side > 0 ? 1 : -1)
        return (0..<count).contains(next) ? next : nil
    }

    /// Fingers moved `points` (positive: to the right, toward the previous space). Past an end, a pull out resists
    /// and a pull back gives the band back 1:1: the band shows at most `bandLimit`, so a pull back by `raw` waited
    /// out up to a page of travel the band did not show (Lucas 2026-12-04: "gets stuck on the +").
    mutating func drag(by points: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        var pages = -points / width
        if raw != 0, neighbor(toward: raw) == nil, (pages > 0) != (raw > 0) {
            let shown = abs(offset), back = min(abs(pages), shown)
            raw = (raw > 0 ? 1 : -1) * Self.unbanded(shown - back)
            pages += (pages > 0 ? -back : back)
        }
        let lower: CGFloat = neighbor(toward: -1) == nil ? -Self.pullLimit : -1
        let upper: CGFloat = neighbor(toward: 1) == nil ? Self.pullLimit : 1
        raw = min(max(raw + pages, lower), upper)
    }

    /// The pull past an end that shows a band of `band` pages (the inverse of `offset`'s band).
    static func unbanded(_ band: CGFloat) -> CGFloat {
        band <= 0 ? 0 : bandLimit * band / max(bandLimit - band, .ulpOfOne)
    }

    /// The page a release settles on, with the fingers' velocity in points
    /// per second (positive: to the right).
    func target(velocity: CGFloat, width: CGFloat) -> Int {
        guard width > 0, let neighbor else { return index }
        let pages = -velocity / width
        let towardNeighbor = (raw > 0) == (pages > 0)
        if abs(pages) >= Self.flickVelocity { return towardNeighbor ? neighbor : index }
        return abs(raw) >= 0.5 ? neighbor : index
    }
}
