import AppKit
import CmuxNextDesign
import QuartzCore

/// What a pull past the last space shows at the sidebar's trailing edge, measured from Arc (a 2x recording, Lucas
/// 2026-12-05): a "+" in a disc slides out from under the edge as the fingers pull, and a ring draws round it from
/// the top, counterclockwise, over the whole pull. A soft halo grows from the edge as the disc comes in. Full, a
/// disc in the text color grows from the center and the "+" shows cut out of it; back under full, it shrinks away.
/// In the sidebar's own colors (`Look`): the selected row's fill and the secondary text, never the space's color
/// (Lucas 2026-12-06: "the colours here are a bit ugly ... blend this in nicer"). Drawn only.
@MainActor final class SpaceCreateCue {
    /// The disc's size, in points (Arc: 27).
    static let diameter: CGFloat = 27
    /// The disc's center from the list's trailing edge at rest, in points (Arc: 25).
    static let inset: CGFloat = 25
    /// The share of the pull over which the disc slides in; the ring fills over all of it.
    static let travelShare: CGFloat = 0.7
    /// The glow's reach into the sidebar, as a share of the list's width (Arc: 80 of 241 pt).
    static let glowReach: CGFloat = 0.33
    /// The glow's reach up and down from the disc, as a multiple of its reach into the sidebar: a halo round the
    /// disc, not a band down the whole edge.
    static let glowAspect: CGFloat = 2
    /// The glow's strength at the edge (the label color's alpha).
    static let glowAlpha: CGFloat = 0.1
    /// The ring's and the "+"'s line, in points.
    static let line: CGFloat = 1.5
    /// On a pull back, the share of the pull over which the disc slides out: above it the disc holds where the pull
    /// took it and only the ring unfills (Lucas 2026-12-06: "the + does not move, but its progress moves backwards").
    static let backShare: CGFloat = 0.35
    /// Once full, the cue stays full down to this fill, so the fingers' tremor at the threshold does not flip it
    /// (and tick the trackpad) on every event.
    static let keepFull: CGFloat = 0.9

    private static let box = CGRect(x: 0, y: 0, width: diameter, height: diameter)
    private static let discPath: CGPath = CGPath(ellipseIn: box, transform: nil)
    private static let ringPath: CGPath = {
        let circle = CGMutablePath()
        circle.addArc(center: CGPoint(x: box.midX, y: box.midY), radius: (diameter - line) / 2,
                      startAngle: -.pi / 2, endAngle: -2.5 * .pi, clockwise: true)
        return circle
    }()
    private static let plusPath: CGPath = {
        let arm: CGFloat = 5.5
        let cross = CGMutablePath()
        cross.move(to: CGPoint(x: box.midX - arm, y: box.midY))
        cross.addLine(to: CGPoint(x: box.midX + arm, y: box.midY))
        cross.move(to: CGPoint(x: box.midX, y: box.midY - arm))
        cross.addLine(to: CGPoint(x: box.midX, y: box.midY + arm))
        return cross
    }()
    private static let glowAlphas: [CGFloat] = [1, 0.83, 0.6, 0.3, 0.1, 0]

    struct PlaceKey: Equatable {
        let list: CGRect
        let flipped: Bool
        let edge: CGRect
        let look: Look
        let isFull: Bool
    }

    /// A pull's step over the threshold, either way: the trackpad ticks on each.
    enum Step { case filled, emptied }

    /// The list's frame, clipping: the disc slides out from under its trailing edge. On top of the rows.
    let layer = CALayer()
    /// The glow: under everything the sidebar draws, so it runs up to the window's top as in Arc.
    let glow = CAGradientLayer()
    /// A release now makes a space.
    private(set) var isFull = false
    /// The "+"'s color now (tests).
    var plusInk: CGColor? { plus.strokeColor }
    /// The disc's fill while the pull fills (tests).
    var discFill: CGColor? { face.fillColor }
    let disc = CALayer()
    private let white = CAShapeLayer()
    private let face = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let plus = CAShapeLayer()
    /// Set by `place`, which always runs before `show`.
    private var look: Look?
    private var size = CGSize.zero
    /// The furthest fill of this pull: under it the pull is going back.
    private var peakFill: CGFloat = 0
    private(set) var appliedPlaceKey: PlaceKey?
    private(set) var appliedLook: Look?

    /// The cue's colors, from the sidebar's theme (`SidebarSpacePaging` reads them in the sidebar's theme scope).
    struct Look: Equatable {
        /// The disc while the pull fills: the selected row's fill.
        var fill: CGColor
        /// The "+" and the ring while the pull fills: the secondary text.
        var ink: CGColor
        /// The disc of a full pull: the primary text.
        var full: CGColor
        /// The "+" on the full disc: the sidebar's background, so it shows cut out.
        var cutout: CGColor
        /// The halo: the label color, at `glowAlpha`.
        var glow: CGColor
    }

    init() {
        let box = Self.box
        let line = Self.line
        let still: [String: any CAAction] = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "colors": NSNull(), "opacity": NSNull(), "strokeEnd": NSNull(),
            "fillColor": NSNull(), "strokeColor": NSNull(),
        ]
        Motion.sidebar.transaction(nil) {
            layer.actions = still
            layer.masksToBounds = true
            layer.addSublayer(disc)
            disc.actions = still
            disc.bounds = box
            // The full disc lies over the fill, under the ring and the "+", and grows from the center when full.
            for shape in [face, white, ring, plus] {
                shape.frame = box
                if shape !== white { shape.actions = still }
                disc.addSublayer(shape)
            }
            white.path = Self.discPath
            white.transform = CATransform3DMakeScale(0.01, 0.01, 1)
            face.path = Self.discPath
            // The ring starts at the top and draws counterclockwise (the cue's layers draw y down, `place`).
            ring.path = Self.ringPath
            ring.fillColor = nil
            ring.lineWidth = line
            ring.lineCap = .round
            ring.strokeEnd = 0
            plus.path = Self.plusPath
            plus.fillColor = nil
            plus.lineWidth = line
            plus.lineCap = .round
            glow.actions = still
            glow.type = .radial
            (glow.startPoint, glow.endPoint) = (CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 1))
            glow.locations = [0, 0.15, 0.4, 0.7, 0.88, 1]
            glow.opacity = 0
        }
    }

    /// Lays the cue on `list` (in its superlayer, whose view is `flipped` or not) and the glow on the list's edge
    /// in the sidebar (`edge`: the list's frame there), in `look`.
    func place(list: CGRect, flipped: Bool, edge listInSidebar: CGRect, look: Look) {
        let key = PlaceKey(list: list, flipped: flipped, edge: listInSidebar, look: look, isFull: isFull)
        guard appliedPlaceKey != key else { return }
        self.look = look
        size = list.size
        let reach = CGSize(width: list.width * Self.glowReach, height: list.width * Self.glowReach * Self.glowAspect)
        let glowFrame = CGRect(x: listInSidebar.maxX - reach.width, y: listInSidebar.midY - reach.height,
                               width: reach.width * 2, height: reach.height * 2)
        let lookChanged = appliedLook != look
        let plusStroke = isFull ? look.cutout : look.ink
        Motion.sidebar.transaction(nil) {
            if layer.frame != list { layer.frame = list }
            let wantFlipped = !flipped // y down inside, so the ring starts at the top
            if layer.isGeometryFlipped != wantFlipped { layer.isGeometryFlipped = wantFlipped }
            // Centered on the edge, so the half past it is clipped and the brightest part sits at the edge.
            if glow.frame != glowFrame { glow.frame = glowFrame }
            if lookChanged {
                glow.colors = Self.glowAlphas.compactMap { look.glow.copy(alpha: Self.glowAlpha * $0) }
                if face.fillColor != look.fill { face.fillColor = look.fill }
                if white.fillColor != look.full { white.fillColor = look.full }
                if ring.strokeColor != look.ink { ring.strokeColor = look.ink }
            }
            if plus.strokeColor != plusStroke { plus.strokeColor = plusStroke }
        }
        appliedLook = look
        appliedPlaceKey = key
    }

    /// The disc's center for `travel` of its way in (0: hidden past the edge, 1: at rest).
    private func center(_ travel: CGFloat) -> CGPoint {
        let hidden = size.width + Self.diameter / 2 + 2, rest = size.width - Self.inset
        return CGPoint(x: hidden + (rest - hidden) * travel, y: size.height / 2)
    }

    /// The disc's way in (0: hidden, 1: at rest) for `fill` of a pull whose furthest fill was `peak`. Going out it
    /// slides in over `travelShare` of the pull, easing into rest. Going back it holds where the pull took it while
    /// the ring unfills, and slides out over the last `backShare` of the pull; a pull out again retraces that.
    static func travel(fill: CGFloat, peak: CGFloat) -> CGFloat {
        func ease(_ share: CGFloat) -> CGFloat {
            let linear = min(1, max(0, share))
            return 1 - (1 - linear) * (1 - linear)
        }
        let out = ease(fill / travelShare)
        guard fill < peak else { return out }
        let back = min(backShare, peak)
        return ease(peak / travelShare) * ease(fill / back)
    }

    /// Shows `fill` of the pull (1: a release makes a space). The step when the cue has just become full or stopped being full.
    @discardableResult func show(fill: CGFloat) -> Step? {
        let full = fill >= (isFull ? Self.keepFull : 1)
        let step: Step? = full == isFull ? nil : full ? .filled : .emptied
        peakFill = max(peakFill, fill)
        let travel = Self.travel(fill: max(0, fill), peak: peakFill)
        let nextPosition = center(travel)
        let nextStrokeEnd = min(1, max(0, fill))
        let nextOpacity = Float(travel)
        if disc.position != nextPosition || ring.strokeEnd != nextStrokeEnd || glow.opacity != nextOpacity || step != nil {
            Motion.sidebar.transaction(nil) {
                if disc.position != nextPosition { disc.position = nextPosition }
                if ring.strokeEnd != nextStrokeEnd { ring.strokeEnd = nextStrokeEnd }
                if glow.opacity != nextOpacity { glow.opacity = nextOpacity }
                if step != nil { plus.strokeColor = full ? look?.cutout : look?.ink }
            }
        }
        if step != nil {
            // The full disc grows from the center over the fill (the cut-out "+" shows on it), or shrinks away.
            Motion.sidebar.transaction(.fadeIn) {
                white.transform = full ? CATransform3DIdentity : CATransform3DMakeScale(0.01, 0.01, 1)
            }
        }
        isFull = full
        return step
    }
}
