import CoreGraphics
import Foundation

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
    /// `viewport`: the part of the track on screen at once, when the track is longer than the screen
    /// (`QuickSlideDockScroll`); the spread is a share of what is on screen. Default: all of it.
    static func make(count: Int, start: CGFloat, length: CGFloat, viewport: CGFloat? = nil, maxBase: CGFloat = 34,
                     maxTile: CGFloat = 54, spread: CGFloat = 0.6) -> QuickSlideFisheye {
        let track = QuickSlideTrack(count: count, start: start, length: length)
        let cell = length / CGFloat(max(1, count))
        let base = min(maxBase, cell * 0.82)
        let seen = min(length, viewport ?? length)
        let radius = min(seen, max(2.5 * cell, 64))
        let wanted = maxTile / max(1, base)
        let allowed = 1 + spread * seen / max(1, radius)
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

/// The dock's row when its tabs do not fit the screen: each entry keeps at least `minCell` points of
/// track (13 points of tile, wide enough for its glyph), so 50 or 200 tabs make a track longer than
/// the screen, and `scroll` says how far along it the screen is. Track points are screen points plus
/// `scroll`; with few tabs the track is the screen and `maxScroll` is 0, as before.
struct QuickSlideDockScroll: Equatable {
    /// The screen part of the track: where it starts and how long it is.
    var start: CGFloat
    var viewport: CGFloat
    var count: Int

    static let minCell: CGFloat = 16

    /// The whole track, in track points (its start is the screen start at scroll 0).
    var track: QuickSlideTrack {
        QuickSlideTrack(count: count, start: start, length: max(viewport, CGFloat(count) * Self.minCell))
    }

    var maxScroll: CGFloat { max(0, track.length - viewport) }

    func clamp(_ scroll: CGFloat) -> CGFloat { min(max(scroll, 0), maxScroll) }

    /// The scroll that puts entry `i` in the middle of the screen (as near as the ends allow).
    func centered(on i: Int) -> CGFloat { clamp(track.center(of: i) - (start + viewport / 2)) }
}

/// Edge scrolling for the dock (the macOS Dock and Finder's drag at a window edge): a finger held in
/// the `zone` points at either screen edge scrolls the row on, faster the deeper it is and the longer
/// it stays, so every tab of a long pane is reachable in one gesture.
enum QuickSlideEdgeScroll {
    /// How far in from each screen edge the zone reaches.
    static let zone: CGFloat = 56
    /// Points per second at the zone's inner edge and added at the screen's edge, at first.
    /// (At 16 points a tab: 8 tabs a second at the zone's inner edge, 40 at the screen's edge.)
    static let slowest: CGFloat = 120
    static let deeper: CGFloat = 520
    /// How much faster it gets per second held, up to `longest` seconds.
    static let ramp: CGFloat = 1.8
    static let longest: Double = 2
    static let fastest: CGFloat = 4000

    /// -1...1: how deep the finger at `x` is in the left (negative) or right (positive) zone of a
    /// screen `width` wide; 0 outside both. With side safe-area insets the zones run in from the
    /// band between them (a finger on a side bar is at full depth), so both stay reachable.
    static func depth(finger x: CGFloat, width: CGFloat, leading: CGFloat = 0, trailing: CGFloat = 0) -> CGFloat {
        let x = x - leading, width = width - leading - trailing
        guard width > 2 * zone else { return 0 }
        if x < zone { return -min(1, (zone - x) / zone) }
        if x > width - zone { return min(1, (x - (width - zone)) / zone) }
        return 0
    }

    /// Points per second (signed like `depth`) after the finger has held in the zone for `held` seconds.
    static func velocity(depth: CGFloat, held: Double) -> CGFloat {
        guard depth != 0 else { return 0 }
        let base = slowest + deeper * abs(depth)
        let speed = min(fastest, base * (1 + ramp * CGFloat(min(max(held, 0), longest))))
        return depth < 0 ? -speed : speed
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

/// How sharp the dock's frozen previews are drawn (`QuickSlidePreviewStore`): at the screen's scale
/// while `count` stills of a `card`-sized preview fit in `bytes`, coarser past that (down to
/// `floor`), so 50 or 200 tabs cost a bounded amount of memory. A still is 4 bytes a pixel.
enum QuickSlidePreviewBudget {
    static let bytes = 24 * 1024 * 1024
    static let floor: CGFloat = 0.75
    /// The sharpest a still is drawn: a 190-point card at 2x is already finer than the page it
    /// shrinks (the page is scaled to under half), and 3x stills were 2.7 MB textures each.
    static let ceiling: CGFloat = 2

    static func scale(count: Int, card: CGSize, display: CGFloat, bytes: Int = Self.bytes) -> CGFloat {
        let area = max(1, card.width * card.height) * 4
        let fit = (CGFloat(bytes) / (CGFloat(max(1, count)) * area)).squareRoot()
        return min(max(display, 1), ceiling, max(floor, fit))
    }

    /// The bytes `count` stills take at `scale` (what the budget bounds).
    static func cost(count: Int, card: CGSize, scale: CGFloat) -> Int {
        let w = Int((card.width * scale).rounded(.up)), h = Int((card.height * scale).rounded(.up))
        return count * w * h * 4
    }
}

/// The dock's landing (Aziz, 2026-12-03: "when I finally select a tab by horizontally sliding, the
/// transition to that tab is inaccurate, the tab rect ends up in the wrong place and wrong scale"):
/// the preview card's rect as it was on screen at the lift is the start, the page's frame (the
/// screen) is the end, and one progress on one curve carries every edge straight from one to the
/// other. The card's picture is the page laid out at its full size and scaled to the card's width,
/// so at every step it is the page at that rect's scale, and at the end it is the page.
enum QuickSlideLanding {
    /// The docked card's corner radius, and its hairline's opacity.
    static let cardRadius: CGFloat = 18

    /// The card's page as it pops in (another tab's page swapped in) at animated count `value` of
    /// `target` pops: 0.95 as the newest pop starts (`value` one short), 1 as it lands, a hair past 1
    /// on a spring's overshoot. A pop that starts before the last one landed starts at 0.95 again.
    static func popScale(value: Double, target: Double) -> CGFloat {
        0.95 + 0.05 * CGFloat(max(0, 1 - (target - value)))
    }

    /// The docked card: centered on the dock's focus (the point under the finger, behind its spring),
    /// kept `margin` in from the screen's sides (inside its side safe-area insets), `top` under the
    /// shelf; `open` (0 closed, 1 open)
    /// shrinks it toward its top edge's middle (0.86 closed). Its height is the page's proportion
    /// of its width, as far as the screen leaves room (`bottom` is the lowest it may reach).
    static func dockedCard(focus: CGFloat, top: CGFloat, card: CGSize, screenWidth: CGFloat, bottom: CGFloat,
                           open: CGFloat, margin: CGFloat = 12, safeLeading: CGFloat = 0, safeTrailing: CGFloat = 0) -> CGRect {
        let w = card.width, h = max(1, min(card.height, bottom - top))
        let cx = min(max(focus, safeLeading + w / 2 + margin), screenWidth - safeTrailing - w / 2 - margin)
        let s = 0.86 + 0.14 * open
        return CGRect(x: cx - w * s / 2, y: top, width: w * s, height: h * s)
    }

    /// The rect at `progress` from `from` (0) to `to` (1): each edge on a straight line.
    static func rect(from: CGRect, to: CGRect, progress p: CGFloat) -> CGRect {
        CGRect(x: from.minX + (to.minX - from.minX) * p, y: from.minY + (to.minY - from.minY) * p,
               width: from.width + (to.width - from.width) * p, height: from.height + (to.height - from.height) * p)
    }

    static func radius(from: CGFloat, to: CGFloat, progress p: CGFloat) -> CGFloat {
        from + (to - from) * p
    }

    /// The landing's timing: a cubic Bézier (`QuickSlideLayer.landingCurve`) fitted to a spring
    /// with no bounce (`.smooth`, response 0.38 s) to within 1.3% of the way, which ends on the
    /// page at `duration`. The spring called itself done at about 98.4% of the way, and its
    /// completion opened the tab, whose first layout held the main thread for 130-670 ms: the
    /// next frame, after that, put the card on the page in one step (16e run 0f4413f3: every
    /// landing's biggest step was that last one; with `early`, which opens the tab at the lift,
    /// none was). The curve is done only on the page; its last 40 ms move it under half a point.
    static let curve = (x1: CGFloat(0.2), y1: CGFloat(0.1), x2: CGFloat(0.2), y2: CGFloat(1))
    static let duration: Double = 0.4

    /// The curve's progress at `t` of its duration (0...1): what the card's rect is drawn at.
    static func timing(_ t: CGFloat) -> CGFloat {
        // The ends are exact: the bisection below lands within 2^-40 of u = 0 or 1, not on it, so the
        // first frame drew the card 1e-13 of the way off its start (#74534).
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let x = t
        let c = curve
        func bezier(_ a: CGFloat, _ b: CGFloat, _ u: CGFloat) -> CGFloat {
            3 * (1 - u) * (1 - u) * u * a + 3 * (1 - u) * u * u * b + u * u * u
        }
        // The curve's x is increasing in u: bisect for the u whose x is `x`.
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<40 {
            let u = (lo + hi) / 2
            if bezier(c.x1, c.x2, u) < x { lo = u } else { hi = u }
        }
        return bezier(c.y1, c.y2, (lo + hi) / 2)
    }

    /// The docked card's size on a screen `screen` big: the page's proportions at 46% of the screen's
    /// width, at most 190 points, so the card is the page scaled down and grows into it by scaling alone.
    static func cardSize(screen size: CGSize) -> CGSize {
        let w = min(190, size.width * 0.46)
        return CGSize(width: w, height: (w * size.height / max(1, size.width)).rounded())
    }

    /// The page's scale in a card `width` wide: the page is laid out at its full width.
    static func contentScale(width: CGFloat, page: CGSize) -> CGFloat {
        page.width > 0 ? width / page.width : 1
    }

    /// 0 at `a` and below, 1 at `b` and above, smooth between.
    static func smoothstep(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = min(max((x - a) / max(0.0001, b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// The frames a landing drew (`QuickSlideLanding`), and what they say: where it started against the
/// card's rect at the lift, where it ended against the page's frame, the biggest step between two
/// frames against the ones beside it (a jump), and how far any edge went past its end (an overshoot).
/// The UI tests read `summary` and the frames from the strip's accessibility value.
struct QuickSlideLandTrace: Equatable {
    struct Frame: Equatable {
        /// Seconds since the lift.
        var t: Double
        var progress: CGFloat
        var rect: CGRect
        var radius: CGFloat
        var opacity: CGFloat
    }

    var variant: String
    /// The card's rect in the last frame drawn before the lift, and the page's frame.
    var from: CGRect
    var to: CGRect
    var frames: [Frame] = []

    /// Every edge's distance between two rects: the largest.
    static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
    }

    /// The first frame against the card at the lift (0: it starts where the card was).
    var startError: CGFloat { frames.first.map { Self.distance($0.rect, from) } ?? .infinity }
    /// The last frame against the page's frame (0: it ends exactly on the page).
    var endError: CGFloat { frames.last.map { Self.distance($0.rect, to) } ?? .infinity }

    /// How far any edge went past the page's (or back past the card's) on its way.
    var overshoot: CGFloat {
        var worst: CGFloat = 0
        for f in frames {
            let edges: [(CGFloat, CGFloat, CGFloat)] = [(f.rect.minX, from.minX, to.minX), (f.rect.minY, from.minY, to.minY),
                                                        (f.rect.maxX, from.maxX, to.maxX), (f.rect.maxY, from.maxY, to.maxY)]
            for (v, a, b) in edges {
                let lo = min(a, b), hi = max(a, b)
                worst = max(worst, lo - v, v - hi)
            }
        }
        return worst
    }

    /// Every edge moves one way only, from the card's toward the page's.
    var monotonic: Bool {
        guard frames.count > 1 else { return true }
        for k in 1..<frames.count {
            let a = frames[k - 1].rect, b = frames[k].rect
            let pairs: [(CGFloat, CGFloat, CGFloat)] = [(a.minX, b.minX, to.minX - from.minX), (a.minY, b.minY, to.minY - from.minY),
                                                        (a.maxX, b.maxX, to.maxX - from.maxX), (a.maxY, b.maxY, to.maxY - from.maxY)]
            for (p, q, dir) in pairs where (q - p) * dir < -0.01 { return false }
        }
        return true
    }

    /// The biggest frame-to-frame step of any edge, in points.
    var maxStep: CGFloat {
        guard frames.count > 1 else { return 0 }
        return (1..<frames.count).map { Self.distance(frames[$0 - 1].rect, frames[$0].rect) }.max() ?? 0
    }

    /// A jump: the biggest step over the larger of the steps just before and after it (a spring's
    /// steps change gradually, about 1 to 1.6 between frames at 60 Hz; a frame the display dropped
    /// doubles one). The first step is from the card's rect at the lift, so a card that leaps as the
    /// finger lifts shows too. Steps under 2 points never count.
    var jumpRatio: CGFloat {
        guard frames.count > 1 else { return 1 }
        let rects = [from] + frames.map(\.rect)
        let steps = (1..<rects.count).map { Self.distance(rects[$0 - 1], rects[$0]) }
        var worst: CGFloat = 1
        for k in steps.indices where steps[k] >= 2 {
            let before = k > 0 ? steps[k - 1] : 0, after = k + 1 < steps.count ? steps[k + 1] : 0
            worst = max(worst, steps[k] / max(1, max(before, after)))
        }
        return worst
    }

    /// `land snapshot frames 31 start 0.0 end 0.0 over 0.0 step 41.2 jump 1.40 mono 1`.
    var summary: String {
        let f = { (v: CGFloat, digits: Int) in String(format: "%.\(digits)f", Double(v)) }
        return "land \(variant) frames \(frames.count) start \(f(startError, 1)) end \(f(endError, 1)) over \(f(overshoot, 1))"
            + " step \(f(maxStep, 1)) jump \(f(jumpRatio, 2)) mono \(monotonic ? 1 : 0)"
    }

    /// The frames, `t:x,y,w,h,r,o;` in milliseconds and points.
    var encoded: String {
        frames.map { f in
            String(format: "%.0f:%.1f,%.1f,%.1f,%.1f,%.1f,%.2f", f.t * 1000, Double(f.rect.minX), Double(f.rect.minY),
                   Double(f.rect.width), Double(f.rect.height), Double(f.radius), Double(f.opacity))
        }.joined(separator: ";")
    }
}
