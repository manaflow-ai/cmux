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

/// The `dock` quick slide's fisheye: the macOS Dock's magnification along one row. Each entry has
/// a base cell on the track; near the focus (the finger, behind its spring) cells widen by up to
/// `magnification`, over `radius` points of the base track on either side, with a raised-cosine
/// falloff. Positions come from integrating that scale, so the point under the focus stays under
/// it, every entry keeps its order, and nothing jumps: the whole row is one smooth function of
/// the focus, which is what the spring animates.
struct QuickSlideFisheye: Equatable {
    var track: QuickSlideTrack
    /// The widest scale, at the focus (1: no magnification).
    var magnification: CGFloat
    /// How far from the focus, in base points, the magnification reaches zero.
    var radius: CGFloat

    /// The row for `count` entries on a track `length` long: base tiles of at most `maxBase`
    /// points, swelling to at most `maxTile` under the finger, the row spreading by at most
    /// `spread` of the track (so with 40 tabs it still mostly fits on the screen).
    static func make(count: Int, start: CGFloat, length: CGFloat, maxBase: CGFloat = 34, maxTile: CGFloat = 54,
                     spread: CGFloat = 0.6) -> QuickSlideFisheye {
        let track = QuickSlideTrack(count: count, start: start, length: length)
        let cell = length / CGFloat(max(1, count))
        let base = min(maxBase, cell * 0.82)
        let radius = min(length, max(2.5 * cell, 64))
        let wanted = maxTile / max(1, base)
        let allowed = 1 + spread * length / max(1, radius)
        return QuickSlideFisheye(track: track, magnification: max(1, min(wanted, allowed)), radius: radius)
    }

    /// The base tile size (before magnification).
    var baseTile: CGFloat { min(34, track.length / CGFloat(max(1, track.count)) * 0.82) }

    /// The scale at base distance `d` from the focus: `magnification` at 0, 1 past `radius`.
    func scale(atDistance d: CGFloat) -> CGFloat {
        guard abs(d) < radius else { return 1 }
        return 1 + (magnification - 1) * (1 + cos(.pi * d / radius)) / 2
    }

    /// Where base point `u` lands on screen with the focus at `focus`: `u` plus the integral of the
    /// extra scale from the focus to `u`.
    func position(of u: CGFloat, focus: CGFloat) -> CGFloat {
        let d = min(max(u - focus, -radius), radius)
        let integral = d / 2 + radius / (2 * .pi) * sin(.pi * d / radius)
        return u + (magnification - 1) * integral
    }

    /// Entry `i`'s center and its size on screen.
    func item(_ i: Int, focus: CGFloat) -> (center: CGFloat, size: CGFloat) {
        let c = track.center(of: i)
        let size = baseTile * scale(atDistance: c - focus)
        return (position(of: c, focus: focus), size)
    }

    /// The focus a finger at `x` drives: the finger itself on the track; past either end it pulls
    /// on with a quarter of its travel (the rubber band of a detent at the first and last entry).
    func focus(forFinger x: CGFloat) -> CGFloat {
        let low = track.center(of: 0), high = track.center(of: track.count - 1)
        if x < low { return low - (low - x) * 0.25 }
        if x > high { return high + (x - high) * 0.25 }
        return x
    }
}

/// Frame intervals while a quick slide runs (CADisplayLink), summarized for the fleet's frame-timing
/// evidence: how many frames, the median and 95th percentile interval, the longest, the display's
/// own budget per frame, and how many frames took longer than one and a half budgets (hitches).
struct QuickSlideFrameStats: Equatable {
    var intervals: [Double] = []
    var budget: Double = 0
    /// The main thread's busy time in each display frame (the run loop awake, not waiting).
    var busy: [Double] = []
    /// View body evaluations during the hold, by view (`layer`, `row`, `card`).
    var bodies: [String: Int] = [:]

    mutating func addBusy(_ seconds: Double) {
        guard seconds >= 0, seconds < 1 else { return }
        busy.append(seconds)
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    mutating func add(_ interval: Double, budget: Double) {
        guard interval > 0, interval < 1 else { return }
        intervals.append(interval)
        if budget > 0 { self.budget = budget }
    }

    func percentile(_ p: Double) -> Double { Self.percentile(intervals, p) }

    var hitches: Int { budget > 0 ? intervals.filter { $0 > budget * 1.5 }.count : 0 }

    /// `frames 240 p50 8.3 p95 8.4 max 16.7 budget 8.3 hitches 1 fps 120 main p50 3.1 p95 6.0 max 9.2 over 0
    /// bodies card 4 layer 60 row 240` (milliseconds; `over`: frames whose main-thread time passed the budget).
    var summary: String {
        let ms = { (v: Double) in String(format: "%.1f", v * 1000) }
        let fps = percentile(0.5) > 0 ? Int((1 / percentile(0.5)).rounded()) : 0
        var line = "frames \(intervals.count) p50 \(ms(percentile(0.5))) p95 \(ms(percentile(0.95))) max \(ms(intervals.max() ?? 0)) budget \(ms(budget)) hitches \(hitches) fps \(fps)"
        if !busy.isEmpty {
            let over = budget > 0 ? busy.filter { $0 > budget }.count : 0
            line += " main p50 \(ms(Self.percentile(busy, 0.5))) p95 \(ms(Self.percentile(busy, 0.95))) max \(ms(busy.max() ?? 0)) over \(over)"
        }
        if !bodies.isEmpty {
            line += " bodies " + bodies.keys.sorted().map { "\($0) \(bodies[$0] ?? 0)" }.joined(separator: " ")
        }
        return line
    }
}
