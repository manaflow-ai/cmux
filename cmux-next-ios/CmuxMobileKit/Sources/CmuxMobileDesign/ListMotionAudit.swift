// DEBUG and Demo builds only: the strict motion check of the Workspaces volatility bench
// (verify/volatility/README.md, "Snaps, pops and vanishes").
#if DEBUG
import CoreGraphics
import Foundation

/// Watches every row on screen, frame by frame, as the render draws it (presentation layers), and
/// counts each way a row can change on screen without an animation the eye can follow:
///
/// - **snap**: a row moved on screen against the rows around it (a reorder, a row coming or going
///   above it, a row above it growing) by more than `snapBar` in one frame, starting from rest. A
///   row that slides there moves a few points a frame on an ease curve, so its motion from one
///   frame to the next changes by little; a snap goes from still to the whole distance at once.
/// - **resize**: a row's drawn height changed by more than `resizeBar` in one frame with no
///   animation of its bounds.
/// - **pop**: a row appeared inside the screen (not past an edge the list's motion brought it in
///   from) fully opaque, with no fade.
/// - **vanish**: a row inside the screen was gone the next frame, with no copy of it fading or
///   sliding out and no animated apply drawing it out.
///
/// Whole-list motion (a scroll, the row being read put back in place) moves every row by the
/// same amount: the frame's median motion is taken out first, so only rows that move against
/// their neighbours count. A whole-list jump is the viewport drift check's (`measureDrift`).
public struct ListMotionAudit {
    /// One row cell as drawn this frame: its top in the list's visible bounds, its height, its
    /// opacity, and which of its layer's animations are running.
    public struct Row: Equatable {
        public var id: String
        public var top: CGFloat
        public var height: CGFloat
        public var opacity: Float
        /// A position, frame or transform animation runs on the cell's layer.
        public var movesAnimated: Bool
        /// A bounds (height) animation runs.
        public var resizesAnimated: Bool
        /// An opacity animation runs.
        public var fadesAnimated: Bool
        /// What drew the row this frame (the cell, its animations, where its layer is in the model),
        /// written into a finding so a snap says which case it was.
        public var note: String
        /// The row's model place and its own animations, when the rig read them: then a snap is
        /// judged exactly (`Curve`), not from how its step changes from frame to frame.
        public var curve: Curve?

        public init(id: String, top: CGFloat, height: CGFloat, opacity: Float = 1, movesAnimated: Bool = false,
                    resizesAnimated: Bool = false, fadesAnimated: Bool = false, note: String = "", curve: Curve? = nil) {
            self.id = id
            self.top = top
            self.height = height
            self.opacity = opacity
            self.movesAnimated = movesAnimated
            self.resizesAnimated = resizesAnimated
            self.fadesAnimated = fadesAnimated
            self.note = note
            self.curve = curve
        }
    }

    /// A row as the render draws it at any time: its model top (in the list's visible bounds) and
    /// height, plus each additive animation of its place (`position.y`) or height
    /// (`bounds.size.height`), evaluated on its own timing curve. Between two frames a row drawn
    /// with no discontinuity keeps `top(at:)` whatever its model did: a model move that comes with
    /// a slide from the old place reads the same at the slide's start. A snap is a jump in it.
    public struct Curve: Equatable {
        public struct Slide: Equatable {
            public enum Property: Equatable { case place, height }
            public var property: Property
            public var from: CGFloat
            /// Media time it began; nil: committed this pass, begins at the frame's time.
            public var begin: CFTimeInterval?
            public var duration: CFTimeInterval
            /// The timing curve's control points (x1, y1, x2, y2).
            public var control: (CGFloat, CGFloat, CGFloat, CGFloat)

            public init(property: Property, from: CGFloat, begin: CFTimeInterval?, duration: CFTimeInterval,
                        control: (CGFloat, CGFloat, CGFloat, CGFloat) = (0.42, 0, 0.58, 1)) {
                self.property = property
                self.from = from
                self.begin = begin
                self.duration = duration
                self.control = control
            }

            public static func == (a: Slide, b: Slide) -> Bool {
                a.property == b.property && a.from == b.from && a.begin == b.begin && a.duration == b.duration
                    && a.control == b.control
            }

            /// The additive value at `time` (from `from` to 0).
            func value(at time: CFTimeInterval, frameTime: CFTimeInterval) -> CGFloat {
                let start = begin ?? frameTime
                guard duration > 0 else { return 0 }
                let x = min(max((time - start) / duration, 0), 1)
                return from * (1 - Self.ease(CGFloat(x), control))
            }

            /// A cubic Bezier timing curve's progress at `x` (Newton, then bisection).
            static func ease(_ x: CGFloat, _ c: (CGFloat, CGFloat, CGFloat, CGFloat)) -> CGFloat {
                if x <= 0 { return 0 }
                if x >= 1 { return 1 }
                func bez(_ t: CGFloat, _ p1: CGFloat, _ p2: CGFloat) -> CGFloat {
                    let u = 1 - t
                    return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t
                }
                var lo: CGFloat = 0, hi: CGFloat = 1, t = x
                for _ in 0..<40 {
                    let v = bez(t, c.0, c.2)
                    if abs(v - x) < 1e-5 { break }
                    if v < x { lo = t } else { hi = t }
                    t = (lo + hi) / 2
                }
                return bez(t, c.1, c.3)
            }
        }

        public var model: CGFloat
        public var slides: [Slide]

        public init(model: CGFloat, slides: [Slide] = []) {
            self.model = model
            self.slides = slides
        }

        /// The top drawn at `time`; `frameTime` is when slides not yet begun begin.
        public func top(at time: CFTimeInterval, frameTime: CFTimeInterval) -> CGFloat {
            var top = model
            for slide in slides {
                let v = slide.value(at: time, frameTime: frameTime)
                top += slide.property == .place ? v : -v / 2
            }
            return top
        }

        /// The same, with the slides not yet begun given `frameTime` as their start.
        func resolved(_ frameTime: CFTimeInterval) -> Curve {
            Curve(model: model, slides: slides.map { var s = $0; s.begin = s.begin ?? frameTime; return s })
        }
    }

    /// One frame: the rows drawn, the band of the screen rows are read in (between the bars), and
    /// whether the frame can be judged (not after a hitch, a jump the rig made, or an inset change).
    public struct Frame {
        public var rows: [Row]
        public var visibleTop: CGFloat
        public var visibleBottom: CGFloat
        /// Rows drawn out by a copy since the last frame (`ListApplyProbe.onLeaving`).
        public var leaving: Set<String>
        /// An apply UIKit animates itself (deletions it fades) runs.
        public var systemAnimation: Bool
        public var judged: Bool
        /// The media time the frame is drawn at (rows' `Curve`s are read at it).
        public var time: CFTimeInterval

        public init(rows: [Row], visibleTop: CGFloat, visibleBottom: CGFloat, leaving: Set<String> = [],
                    systemAnimation: Bool = false, judged: Bool = true, time: CFTimeInterval = 0) {
            self.rows = rows
            self.visibleTop = visibleTop
            self.visibleBottom = visibleBottom
            self.leaving = leaving
            self.systemAnimation = systemAnimation
            self.judged = judged
            self.time = time
        }
    }

    public enum Kind: String, CaseIterable {
        case snap, resize, pop, vanish
    }

    /// One finding: what, which row, by how much (points; 0 for pops and vanishes).
    public struct Finding: Equatable {
        public var kind: Kind
        public var id: String
        public var points: CGFloat
        /// The row as drawn the frame before and this frame (`Row.note`); not compared.
        public var note: String

        public init(kind: Kind, id: String, points: CGFloat, note: String = "") {
            self.kind = kind
            self.id = id
            self.points = points
            self.note = note
        }

        public static func == (a: Finding, b: Finding) -> Bool {
            a.kind == b.kind && a.id == b.id && a.points == b.points
        }
    }

    /// Over this in one frame from rest, a row moving against its neighbours with no animation of
    /// its own snapped. With an animation of its own, `animatedSnapBar`: an ease-in-out slide of a
    /// whole screen (800 pt, 0.3 s) changes its step by at most 11 pt a frame at 60 Hz.
    public static let snapBar: CGFloat = 4
    public static let animatedSnapBar: CGFloat = 16
    public static let resizeBar: CGFloat = 2
    /// A row this close to the band's edges (beyond the list's own motion) came in or went past them.
    public static let edgeSlack: CGFloat = 2

    private var last: [String: Row] = [:]
    private var lastRelative: [String: CGFloat] = [:]
    private var lastBand: (top: CGFloat, bottom: CGFloat)?

    public init() {}

    /// Judges `frame` against the last one and returns what it found.
    public mutating func add(_ frame: Frame) -> [Finding] {
        defer {
            last = Dictionary(frame.rows.map { row in
                var row = row
                row.curve = row.curve?.resolved(frame.time)
                return (row.id, row)
            }, uniquingKeysWith: { first, _ in first })
            lastBand = (frame.visibleTop, frame.visibleBottom)
        }
        guard frame.judged, !last.isEmpty, let band = lastBand else {
            lastRelative = [:]
            return []
        }
        var findings: [Finding] = []
        let now = Dictionary(frame.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let common = frame.rows.filter { last[$0.id] != nil }
        // The whole list's motion: the median of the rows with no motion of their own. Taken over
        // every row, a frame where most rows slid by 13.8 pt made the still rows above them read
        // as snapping 13.8 pt (burst-40, 2026-12-16); rows that slide are judged against the rest.
        let still = common.filter { !$0.movesAnimated }
        let moves = (still.isEmpty ? common : still).map { $0.top - last[$0.id]!.top }
        let median = Self.median(moves) ?? 0
        let reach = abs(median) + Self.edgeSlack
        // With every row's curve read: how far each row's drawn top jumped between what its last
        // frame's model and animations draw now and what this frame's do, the whole list's jump
        // (a scroll, the reader kept in place) taken out. No step heuristics: a slide on any
        // curve, at any frame pace, reads 0; a model move with no slide reads its distance.
        let exact = !common.isEmpty && common.allSatisfy { $0.curve != nil && last[$0.id]?.curve != nil }
        var jumps: [String: CGFloat] = [:]
        if exact {
            for row in common {
                let was = last[row.id]!.curve!.top(at: frame.time, frameTime: frame.time)
                jumps[row.id] = row.curve!.top(at: frame.time, frameTime: frame.time) - was
            }
        }
        let jumpMedian = Self.median(Array(jumps.values)) ?? 0
        var relative: [String: CGFloat] = [:]
        for row in common {
            let before = last[row.id]!
            let rel = (row.top - before.top) - median
            relative[row.id] = rel
            if let jump = jumps[row.id] {
                let off = jump - jumpMedian
                if abs(off) > Self.snapBar { findings.append(Finding(kind: .snap, id: row.id, points: off, note: "\(before.note) > \(row.note)")) }
            } else {
                let change = abs(rel - (lastRelative[row.id] ?? 0))
                let bar = row.movesAnimated ? Self.animatedSnapBar : Self.snapBar
                if abs(rel) > bar, change > bar { findings.append(Finding(kind: .snap, id: row.id, points: rel, note: "\(before.note) > \(row.note)")) }
            }
            let grew = row.height - before.height
            if abs(grew) > Self.resizeBar, !row.resizesAnimated {
                findings.append(Finding(kind: .resize, id: row.id, points: grew))
            }
        }
        lastRelative = relative
        func inside(_ row: Row, top: CGFloat, bottom: CGFloat) -> Bool {
            row.top >= top + reach && row.top + row.height <= bottom - reach
        }
        for row in frame.rows where last[row.id] == nil {
            guard inside(row, top: frame.visibleTop, bottom: frame.visibleBottom) else { continue }
            if row.opacity >= 0.99, !row.fadesAnimated, !row.movesAnimated {
                findings.append(Finding(kind: .pop, id: row.id, points: 0))
            }
        }
        for (id, row) in last where now[id] == nil {
            guard inside(row, top: band.top, bottom: band.bottom), !frame.leaving.contains(id), !frame.systemAnimation else { continue }
            findings.append(Finding(kind: .vanish, id: id, points: 0, note: row.note))
        }
        return findings
    }

    /// Forgets the last frame (the list left the screen, or the rig moved it at once).
    public mutating func reset() {
        last = [:]
        lastRelative = [:]
        lastBand = nil
    }

    static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}
#endif
