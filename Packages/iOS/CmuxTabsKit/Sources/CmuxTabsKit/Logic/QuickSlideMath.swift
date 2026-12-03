import CoreGraphics

/// A straight track the finger slides along to pick one of `count` entries (the quick slide's
/// rail, its scrubber): the track is cut into `count` equal cells, as the Contacts index rail
/// cuts its height into letters. Past either end the finger keeps the first or the last entry,
/// so a slide off the end always lands on the last tab (or New Tab after it).
struct QuickSlideTrack: Equatable {
    var count: Int
    /// Where the track starts and how long it is, on the axis it runs along.
    var start: CGFloat
    var length: CGFloat

    /// The entry under the finger at `p`.
    func index(at p: CGFloat) -> Int {
        guard count > 0 else { return 0 }
        guard length > 0 else { return 0 }
        let cell = Int(((p - start) / length * CGFloat(count)).rounded(.down))
        return min(max(cell, 0), count - 1)
    }

    /// The middle of entry `i`'s cell.
    func center(of i: Int) -> CGFloat {
        guard count > 0 else { return start }
        let i = min(max(i, 0), count - 1)
        return start + (CGFloat(i) + 0.5) * length / CGFloat(count)
    }

    /// The entries the track labels when it is `length` long and a label needs `spacing`
    /// points: every entry when they fit, else every k-th one, always with the first and the
    /// last (the Contacts index drops letters for dots the same way on a short screen).
    func labeled(spacing: CGFloat) -> [Int] {
        guard count > 0 else { return [] }
        let fits = max(2, Int((length / max(1, spacing)).rounded(.down)))
        if count <= fits { return Array(0..<count) }
        let step = Int((CGFloat(count - 1) / CGFloat(fits - 1)).rounded(.up))
        var picked = Array(stride(from: 0, to: count - 1, by: max(1, step)))
        // The last entry always shows; drop the one before it when they would touch.
        if let before = picked.last, count - 1 - before < max(1, step) / 2 + 1, picked.count > 1 { picked.removeLast() }
        picked.append(count - 1)
        return picked
    }
}

/// The `fling` quick slide: the paged strip without its one-page cap. A release snaps to the
/// page the throw would stop on; a hard throw (past `slam`) goes straight to the first or the
/// last tab; a slow release dragged out onto the New Tab chip opens a tab.
enum QuickSlideFling {
    /// Points per second past which a throw goes all the way to an end. A thumb's quick flick
    /// across the bar measures 1500-2000 (XCUITest's hardest throw on the fleet: 1847); an
    /// ordinary page flick stays under 1200.
    static let slam: CGFloat = 1500
    /// How much farther than SwiftUI's predicted end a throw carries (the strip's chips are wide:
    /// a throw at the plain prediction moved one or two chips).
    static let carry: CGFloat = 2.4

    /// The page a release lands on. `position` is the row's page under the finger at release,
    /// `projected` the page the throw would stop on, `velocity` positive toward later tabs.
    /// `lastTab` is the last real tab's page and `newTab` the New Tab chip's page, if any.
    static func target(position: CGFloat, projected: CGFloat, velocity: CGFloat, lastTab: Int, newTab: Int?) -> Int {
        let lastTab = max(0, lastTab)
        if let newTab, position > CGFloat(lastTab) + 0.5, abs(velocity) < slam { return newTab }
        if velocity >= slam { return lastTab }
        if velocity <= -slam { return 0 }
        return min(max(Int(projected.rounded()), 0), lastTab)
    }

    /// Where a throw's projection ends, from the row's offset at release and SwiftUI's
    /// predicted further travel of the finger (negative toward later tabs).
    static func projectedOffset(offset: CGFloat, predictedTravel: CGFloat) -> CGFloat {
        offset - predictedTravel * carry
    }
}

/// The `drop` quick slide's panel: the pane's entries as tiles in `columns` columns, dropped
/// down from the bar. The finger keeps sliding from the strip into the panel and lifts on a tile.
struct QuickSlideGrid: Equatable {
    var count: Int
    var columns: Int
    /// The panel's frame (screen points) and the space between tiles and around them.
    var frame: CGRect
    var gap: CGFloat
    /// The tallest a tile may be; rows shrink toward `minTile` to fit many tabs.
    var maxTile: CGFloat
    var minTile: CGFloat = 30

    var rows: Int { count == 0 ? 0 : (count + columns - 1) / max(1, columns) }

    var tileHeight: CGFloat {
        guard rows > 0 else { return maxTile }
        let fit = (frame.height - gap * CGFloat(rows + 1)) / CGFloat(rows)
        return max(minTile, min(maxTile, fit.rounded(.down)))
    }

    var tileWidth: CGFloat {
        (frame.width - gap * CGFloat(columns + 1)) / CGFloat(max(1, columns))
    }

    /// The panel's height for its rows (it never runs past `frame`'s height).
    var height: CGFloat { min(frame.height, gap * CGFloat(rows + 1) + tileHeight * CGFloat(rows)) }

    func tile(_ i: Int) -> CGRect {
        let c = i % max(1, columns), r = i / max(1, columns)
        return CGRect(x: frame.minX + gap + CGFloat(c) * (tileWidth + gap),
                      y: frame.minY + gap + CGFloat(r) * (tileHeight + gap),
                      width: tileWidth, height: tileHeight)
    }

    /// The tile under `p`, counting the gaps around a tile as its own; nil off the panel.
    func index(at p: CGPoint) -> Int? {
        guard count > 0, p.x >= frame.minX, p.x <= frame.maxX, p.y >= frame.minY, p.y <= frame.minY + height else { return nil }
        let c = min(columns - 1, max(0, Int((p.x - frame.minX) / (tileWidth + gap))))
        let r = min(rows - 1, max(0, Int((p.y - frame.minY) / (tileHeight + gap))))
        let i = r * columns + c
        return i < count ? i : nil
    }
}
