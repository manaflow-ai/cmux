import CmuxMetalListCore
import CoreGraphics
import Foundation
import QuartzCore
import simd

// Dots and shimmers, which move on their own: each frame draws them as plain primitives placed for its time.
extension ListRenderer {
    // MARK: Primitives that move on their own

    /// Unix time minus media time, read once: the phase of dots and shimmers comes from the wall clock, as
    /// CmuxSpinner's and the cells' shimmer do, so every row's are in step.
    static let epoch = Date().timeIntervalSince1970 - CACurrentMediaTime()

    /// Where in its cycle a loop of `period` seconds is at media time `time`, 0..<1.
    static func phase(_ time: Double, period: Double) -> Double {
        let p = max(0.05, period)
        let t = ((time + epoch) / p).truncatingRemainder(dividingBy: 1)
        return t < 0 ? t + 1 : t
    }

    /// CmuxSpinner's `.dots` at `item.frame` (its side the frame's shorter one) for `time`: three discs `max(2.5,
    /// side / 5)` across with gaps of 3/4 of one; each rises from 28% to full ink and from 86% to full size by 28% of
    /// the cycle, falls back by 62%, then rests, the next a sixth of a cycle later. Reduce Motion: the rest frame
    /// (ink 100, 70, 40%) breathing to 45% and back once per 2 s.
    static func dots(_ item: ListDrawItem, time: Double, reducedMotion: Bool) -> [ListDrawItem] {
        let side = min(item.frame.width, item.frame.height)
        let d = max(2.5, side * 0.2)
        let gap = d * 0.75
        let left = item.frame.midX - (3 * d + 2 * gap) / 2
        let cycle = Double(item.period)
        let breathe = reducedMotion ? 1 - 0.55 * easeInOut(1 - abs(1 - 2 * phase(time, period: cycle / 0.7))) : 1
        return (0..<3).map { index in
            var ink: Double, size: Double
            if reducedMotion {
                ink = max(0, 1 - 0.3 * Double(index)) * breathe
                size = 1
            } else {
                let t = phase(time - Double(index) * cycle / 6, period: cycle)
                ink = keyframe(t, values: [0.28, 1, 0.28, 0.28], times: [0, 0.28, 0.62, 1])
                size = keyframe(t, values: [0.86, 1, 0.86, 0.86], times: [0, 0.28, 0.62, 1])
            }
            let w = d * CGFloat(size)
            let center = CGPoint(x: left + CGFloat(index) * (d + gap) + d / 2, y: item.frame.midY)
            var dot = ListDrawItem(kind: .rect, frame: CGRect(x: center.x - w / 2, y: center.y - w / 2, width: w, height: w),
                                   color: item.color)
            dot.radius = w / 2
            dot.opacity = item.opacity * CGFloat(ink)
            return dot
        }
    }

    /// The shimmer over a glyph run at `time`: the run again, seen through a band `max(40% of the line, 30 pt)` wide
    /// whose middle is full ink and whose edges fade to nothing, its leading edge going from 40% of the line before
    /// it to its trailing end once per `item.period` (`ShimmerHighlightView`). Two halves: each a clip and a fade.
    static func shimmer(_ item: ListDrawItem, time: Double) -> [ListDrawItem] {
        let width = item.frame.width
        guard width > 0 else { return [] }
        let band = max(width * 0.4, 30)
        let start = item.frame.minX - width * 0.4 + CGFloat(phase(time, period: Double(item.period))) * width * 1.4
        let middle = start + band / 2, end = start + band
        var leading = item, trailing = item
        leading.period = 0
        trailing.period = 0
        leading.clip = CGRect(x: start, y: -100_000, width: band / 2, height: 200_000)
        leading.fade = start...middle
        leading.fadeReversed = true
        trailing.clip = CGRect(x: middle, y: -100_000, width: end - middle, height: 200_000)
        trailing.fade = middle...end
        return [leading, trailing]
    }

    /// A keyframed value at `t` (0...1), eased in and out between keys (CAKeyframeAnimation with easeInEaseOut).
    static func keyframe(_ t: Double, values: [Double], times: [Double]) -> Double {
        for index in 1..<times.count where t <= times[index] {
            let span = times[index] - times[index - 1]
            let local = span > 0 ? (t - times[index - 1]) / span : 1
            return values[index - 1] + (values[index] - values[index - 1]) * easeInOut(local)
        }
        return values.last ?? 0
    }

    /// `CAMediaTimingFunction(name: .easeInEaseOut)`: the cubic Bezier (0.42, 0), (0.58, 1).
    static func easeInOut(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        func bezier(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
        }
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if bezier(mid, 0.42, 0.58) < x { lo = mid } else { hi = mid }
        }
        return bezier((lo + hi) / 2, 0, 1)
    }

    /// Where CoreGraphics puts a glyph's pen before it picks the glyph's pixel and subpixel bin: the nearest 1/512
    /// pixel, halves away from zero. A pen 1/512 pixel short of a bin's edge stays in the bin below; one 1/1024 or
    /// 1/4096 short goes to the next (`ListGlyphBinsTests.coreGraphicsBinsAPenNearAnEdge`, and the 3x golden sweep in
    /// `ListRenderTests`, which a 1/1024 grid broke). A 1/64 grid moved pens within 1/128 pixel of an edge a bin early,
    /// half a pixel at 2x and a whole pixel at 3x (`ListRasterOriginTests`, core lane on 8a455c04).
    static let penGrid = 512.0

    @inline(__always)
    static func rgba(_ color: ListColor, opacity: Float) -> SIMD4<Float> {
        SIMD4(color.r, color.g, color.b, color.a * opacity)
    }
}
