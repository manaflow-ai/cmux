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
/// - **ghostSnap**: the copy that draws a leaving row out (`Ghost`) jumped on screen against the
///   rows around it. A copy fades where its row was, or slides out with the rows beside it.
/// - **overlap**: a copy still drawn lies over or under a row that is at rest: two rows' text in
///   one place. A row sliding over a copy, or fading in where one fades out, is the animation.
/// - **gap**: a band of the screen between two rows that no row and no copy draws, where the
///   frame before had none: rows moved apart with nothing shown between them.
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

    /// The copy that draws a leaving row out, as drawn this frame: its top in the list's visible
    /// bounds, its height and its opacity.
    public struct Ghost: Equatable {
        public var id: String
        public var top: CGFloat
        public var height: CGFloat
        public var opacity: Float

        public init(id: String, top: CGFloat, height: CGFloat, opacity: Float = 1) {
            self.id = id
            self.top = top
            self.height = height
            self.opacity = opacity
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
        /// The copies of leaving rows drawn this frame.
        public var ghosts: [Ghost]
        /// Every cell the list draws this frame that is not one of `rows` (a cell UIKit still
        /// shows for a row it no longer lists as visible): top and height. For the gap check only.
        public var otherCover: [(top: CGFloat, height: CGFloat)]
        /// The list's offset as drawn. Read only when no row is in this frame and the last one (a
        /// scroll faster than a screen a frame, the system's scroll to the top of a long list):
        /// then it says how far the list moved, and rows that far from an edge came or went past it.
        public var offset: CGFloat?

        public init(rows: [Row], visibleTop: CGFloat, visibleBottom: CGFloat, leaving: Set<String> = [],
                    systemAnimation: Bool = false, judged: Bool = true, time: CFTimeInterval = 0,
                    ghosts: [Ghost] = [], otherCover: [(top: CGFloat, height: CGFloat)] = [], offset: CGFloat? = nil) {
            self.offset = offset
            self.ghosts = ghosts
            self.otherCover = otherCover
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
        case snap, resize, pop, vanish, ghostSnap, overlap, gap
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
    /// A copy and a row at rest share more than this height: their text is one over the other.
    public static let overlapBar: CGFloat = 4
    /// A copy fainter than this no longer reads over a row.
    public static let ghostFaint: Float = 0.15
    /// A band this tall between two rows with nothing drawn in it is a gap.
    public static let gapBar: CGFloat = 3

    private var last: [String: Row] = [:]
    private var lastRelative: [String: CGFloat] = [:]
    private var lastBand: (top: CGFloat, bottom: CGFloat)?
    /// How far every row on screen jumped together in the last frame added, as drawn (the median
    /// of the rows' jumps, each read from its exact `Curve`): a scroll's step, the list put
    /// somewhere at once, or 0. Nil when the frame was not judged or a row's curve was not read.
    /// A slide is no jump: rows that slide a line because a row came above them on screen read 0.
    public private(set) var wholeJump: CGFloat?
    private var lastGhosts: [String: Ghost] = [:]
    private var lastOffset: CGFloat?
    private var lastGhostRelative: [String: CGFloat] = [:]
    /// Copies already counted as over a row at rest: one finding a copy, not one a frame.
    private var overlapped: Set<String> = []
    /// Whether the last judged frame had a gap: one finding a gap, not one a frame.
    private var hadGap = false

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
            lastOffset = frame.offset
            lastGhosts = Dictionary(frame.ghosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            overlapped.formIntersection(lastGhosts.keys)
        }
        let widest = Self.widestGap(frame)
        wholeJump = nil
        guard frame.judged, !last.isEmpty, let band = lastBand else {
            lastRelative = [:]
            lastGhostRelative = [:]
            // A gap already there when judging starts (or over a frame not judged) is not counted.
            hadGap = widest != nil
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
        var reach = abs(median) + Self.edgeSlack
        if common.isEmpty, let offset = frame.offset, let lastOffset { reach = max(reach, abs(offset - lastOffset) + Self.edgeSlack) }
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
        if exact { wholeJump = jumpMedian }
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
        // Copies: each moves with the list (the median) or slides on an ease curve from rest.
        var ghostRelative: [String: CGFloat] = [:]
        for ghost in frame.ghosts {
            if let before = lastGhosts[ghost.id] {
                let rel = (ghost.top - before.top) - median
                ghostRelative[ghost.id] = rel
                if abs(rel) > Self.animatedSnapBar, abs(rel - (lastGhostRelative[ghost.id] ?? 0)) > Self.animatedSnapBar {
                    findings.append(Finding(kind: .ghostSnap, id: ghost.id, points: rel))
                }
            }
            guard ghost.opacity > Self.ghostFaint, !overlapped.contains(ghost.id) else { continue }
            for row in common where !row.movesAnimated && !row.fadesAnimated && !row.resizesAnimated && row.id != ghost.id {
                let shared = min(row.top + row.height, ghost.top + ghost.height) - max(row.top, ghost.top)
                if shared > Self.overlapBar {
                    overlapped.insert(ghost.id)
                    findings.append(Finding(kind: .overlap, id: ghost.id, points: shared, note: "over \(row.id)"))
                    break
                }
            }
        }
        lastGhostRelative = ghostRelative
        if let widest, !hadGap { findings.append(Finding(kind: .gap, id: widest.id, points: widest.points)) }
        hadGap = widest != nil
        return findings
    }

    /// Forgets the last frame (the list left the screen, or the rig moved it at once).
    public mutating func reset() {
        last = [:]
        lastRelative = [:]
        lastBand = nil
        lastGhosts = [:]
        lastGhostRelative = [:]
        overlapped = []
        hadGap = false
    }

    /// The tallest band inside the frame's reading band, between two things drawn (rows, other
    /// cells, copies), that nothing draws, when taller than `gapBar`; and what is drawn under it.
    static func widestGap(_ frame: Frame) -> (points: CGFloat, id: String)? {
        var cover = frame.rows.map { (top: $0.top, bottom: $0.top + $0.height, id: $0.id) }
        cover += frame.ghosts.map { (top: $0.top, bottom: $0.top + $0.height, id: $0.id) }
        cover += frame.otherCover.map { (top: $0.top, bottom: $0.top + $0.height, id: "") }
        cover.sort { $0.top < $1.top }
        var widest: (points: CGFloat, id: String)?
        guard var reached = cover.first?.bottom else { return nil }
        for piece in cover.dropFirst() {
            let open = piece.top - reached
            if open > gapBar, reached >= frame.visibleTop + edgeSlack, piece.top <= frame.visibleBottom - edgeSlack,
               open > (widest?.points ?? 0) {
                widest = (open, piece.id)
            }
            reached = max(reached, piece.bottom)
        }
        return widest
    }

    static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}
#endif
