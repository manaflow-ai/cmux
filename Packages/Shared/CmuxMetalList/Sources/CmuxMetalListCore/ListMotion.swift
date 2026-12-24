import CoreGraphics
import Foundation

/// A spring as SwiftUI and Core Animation describe one: `response` (seconds for one undamped oscillation) and
/// `dampingFraction` (1 is critically damped: the fastest settle with no overshoot).
public struct ListSpring: Hashable, Sendable {
    public var response: Double
    public var dampingFraction: Double

    public init(response: Double, dampingFraction: Double = 1) {
        (self.response, self.dampingFraction) = (max(0.01, response), max(0, dampingFraction))
    }

    /// Critically damped.
    public static func critical(_ response: Double) -> ListSpring { ListSpring(response: response) }
    public static let snappy = ListSpring(response: 0.3, dampingFraction: 0.86)
    public static let smooth = ListSpring(response: 0.42, dampingFraction: 1)
    public static let bouncy = ListSpring(response: 0.4, dampingFraction: 0.7)

    /// Core Animation's mass-stiffness-damping form (`CASpringAnimation`), mass 1.
    public init(stiffness: Double, damping: Double) {
        let omega = sqrt(max(0.0001, stiffness))
        self.init(response: 2 * .pi / omega, dampingFraction: damping / (2 * omega))
    }

    var stiffness: Double { pow(2 * .pi / response, 2) }
    var damping: Double { 4 * .pi * dampingFraction / response }
}

/// A cubic Bézier timing curve through (0,0), (x1,y1), (x2,y2), (1,1), as `CAMediaTimingFunction`.
public struct ListBezier: Hashable, Sendable {
    public var x1: Double, y1: Double, x2: Double, y2: Double
    public init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) { (self.x1, self.y1, self.x2, self.y2) = (x1, y1, x2, y2) }

    public static let linear = ListBezier(0, 0, 1, 1)
    public static let easeIn = ListBezier(0.42, 0, 1, 1)
    public static let easeOut = ListBezier(0, 0, 0.58, 1)
    public static let easeInOut = ListBezier(0.42, 0, 0.58, 1)
    /// `CAMediaTimingFunctionName.default`.
    public static let standard = ListBezier(0.25, 0.1, 0.25, 1)

    /// y at x (Newton on x(t), then bisection).
    public func value(at x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        func bez(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
        }
        func slope(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * a + 6 * u * t * (b - a) + 3 * t * t * (1 - b)
        }
        var t = x
        for _ in 0..<8 {
            let error = bez(t, x1, x2) - x
            if abs(error) < 1e-6 { return bez(t, y1, y2) }
            let d = slope(t, x1, x2)
            if abs(d) < 1e-6 { break }
            t -= error / d
        }
        var low = 0.0, high = 1.0
        t = x
        for _ in 0..<30 {
            let value = bez(t, x1, x2)
            if abs(value - x) < 1e-6 { break }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return bez(t, y1, y2)
    }
}

/// How one kind of change moves.
public enum ListCurve: Hashable, Sendable {
    case spring(ListSpring)
    case timing(duration: Double, ListBezier)
    /// Jumps.
    case none
}

/// The list's motion: one curve per kind of change, so a host reproduces its current animations (the Mac
/// sidebar's CA springs, the phone's UICollectionView defaults).
public struct ListMotion: Hashable, Sendable {
    /// Rows that appear: fade in from 0, slide from `insertOffset` points above their slot, scale from
    /// `insertScale`.
    public var insert: ListCurve = .spring(.smooth)
    public var insertOffset: CGFloat = -8
    public var insertScale: CGFloat = 1
    /// Rows that go away: fade out where they were, sliding by `removeOffset`.
    public var remove: ListCurve = .timing(duration: 0.18, .easeOut)
    public var removeOffset: CGFloat = -8
    /// Rows that change slot (reorder, pin, rows above them inserted or removed, a gap opening under a drag).
    public var move: ListCurve = .spring(.smooth)
    /// A tagged primitive whose rotation, position or opacity changed between two layouts of its row (a chevron
    /// turning, a badge appearing, an unread dot fading).
    public var primitive: ListCurve = .spring(.critical(0.25))
    /// The selection highlight moving to the newly selected row.
    public var selection: ListCurve = .spring(.snappy)
    /// Hover highlights fading in and out.
    public var hover: ListCurve = .timing(duration: 0.12, .easeOut)
    /// A row lifting under the pointer (scale to `liftScale`, shadow in) and settling into its slot on drop.
    public var lift: ListCurve = .spring(.snappy)
    public var settle: ListCurve = .spring(.smooth)
    public var liftScale: CGFloat = 1.03
    public var liftOpacity: CGFloat = 0.96
    public var liftShadow = ListLiftShadow()
    /// Programmatic scrolls (scroll to a row) and the Mac's rubber band settling.
    public var scroll: ListSpring = .smooth
    /// A tag's own curve over `primitive` (a status mark on a quicker curve than the row's other parts).
    public var primitiveCurves: [ListTag: ListCurve] = [:]
    /// Tags whose primitive scales from this as it fades in, and to it as it fades out (SwiftUI's
    /// `.opacity.combined(with: .scale(scale:))` transition: a pin glyph). Symbols scale about their centre.
    public var appearScales: [ListTag: CGFloat] = [:]
    /// Tags whose primitive cross-fades when its content changes (SwiftUI's `.contentTransition(.opacity)`: a
    /// status line): the old fades out where it was as the new fades in.
    public var crossfades: Set<ListTag> = []
    /// Tags whose primitive shows at once when it appears and fades out on its curve when it goes (a press fill: on
    /// under the finger, fading after the release, as SwiftUI's button style).
    public var instantAppears: Set<ListTag> = []
    /// Reduce Motion: movement becomes a cross-fade, springs become short fades.
    public var reduced = false

    // Core Animation parity (the Mac sidebar, whose row views move on CASpringAnimations). All off by default, so a
    // host that never sets them (the phone) moves exactly as before.

    /// Springs of tagged primitives follow Core Animation's closed form from their start (`ListSpring.progress`) and end
    /// at their settling time within `springSettle`, as a `CASpringAnimation` does, instead of being stepped.
    public var closedForm = false
    /// The fraction of its travel a spring has left when it ends (`CASpringAnimation.duration` is the settling time
    /// within it: the sidebar's `settlingTime(within: 0.002)`).
    public var springSettle: Double = 0.002
    /// Rows move as additive Core Animation springs: each change adds one more closed-form term from the change's begin
    /// time, and the terms in flight keep running, so a row drawn mid-move is the sum of every move it is in (as the
    /// sidebar's `SidebarDragSpring`). Fades start from the opacity drawn and replace the one running.
    public var additive = false
    /// With `additive`: a new row opens from zero height at the top of its run of new rows (clipped to its open height),
    /// and a removed row closes to zero height at the top of its run, as the sidebar's row views do.
    public var insertGrows = false
    public var removeShrinks = false
    /// With `additive`: how far a row's edges are drawn from their slots at the start of a change (the sidebar's insert
    /// travel cap); nil is the whole distance, 0 lands every row at once.
    public var travel: Double?

    public init() {}

    public static let `default` = ListMotion()

    /// No animation at all (tests, a bench's open phase).
    public static var none: ListMotion {
        var motion = ListMotion()
        motion.insert = .none
        motion.remove = .none
        motion.move = .none
        motion.primitive = .none
        motion.selection = .none
        motion.hover = .none
        motion.lift = .none
        motion.settle = .none
        return motion
    }
}

/// The shadow under a lifted row.
public struct ListLiftShadow: Hashable, Sendable {
    public var color = ListColor(r: 0, g: 0, b: 0, a: 0.22)
    public var blur: CGFloat = 10
    public var offsetY: CGFloat = 4
    public var radius: CGFloat = 8
    public init() {}
}

/// One animated number: a spring toward `target`, or a timing curve from `from` to `target`. Stepped by the frame
/// clock (`step(to:)`), so it is deterministic in tests.
public struct ListAnimatedValue: Sendable {
    public private(set) var value: Double
    public private(set) var target: Double
    public private(set) var velocity: Double = 0
    private var curve: ListCurve = .none
    private var from: Double
    private var start: Double = 0
    private var time: Double = 0
    public private(set) var isAnimating = false
    /// Set: a spring runs Core Animation's closed form from where it started, with no initial velocity (a non-additive
    /// `CASpringAnimation` from the presented value), and lands at its settling time within this fraction.
    public var closedFormSettle: Double?

    public init(_ value: Double) {
        self.value = value
        target = value
        from = value
    }

    /// Moves toward `target` along `curve`, starting at the current value (and keeping a spring's velocity).
    public mutating func animate(to target: Double, curve: ListCurve, now: Double) {
        if case .none = curve { set(target); return }
        if !isAnimating && value == target && target == self.target { return }
        if case .timing = curve { velocity = 0 }
        self.target = target
        self.curve = curve
        from = value
        start = now
        time = now
        isAnimating = value != target || velocity != 0
    }

    /// Starts at `value` and moves to the current target (a FLIP: the new layout is the target, the old position
    /// the start).
    public mutating func animate(from value: Double, curve: ListCurve, now: Double) {
        let target = self.target
        self.value = value
        velocity = 0
        isAnimating = false
        animate(to: target, curve: curve, now: now)
    }

    /// Jumps.
    public mutating func set(_ value: Double) {
        self.value = value
        target = value
        from = value
        velocity = 0
        isAnimating = false
    }

    /// Advances to `now`. Returns whether it is still moving.
    @discardableResult
    public mutating func step(to now: Double) -> Bool {
        guard isAnimating else { time = now; return false }
        let dt = max(0, min(now - time, 0.1))
        time = now
        switch curve {
        case .none:
            set(target)
        case let .timing(duration, bezier):
            // A frame due at the curve's end lands on it: start + duration - start is not
            // always duration in floating point, and one frame more would only wake the loop.
            let progress = duration > 0 ? (now - start) / duration : 1
            if progress >= 1 - 1e-9 {
                set(target)
            } else {
                value = from + (target - from) * bezier.value(at: progress)
            }
        case let .spring(spring) where closedFormSettle != nil:
            let elapsed = now - start
            if elapsed >= spring.settlingTime(within: closedFormSettle ?? 0.002) {
                set(target)
            } else {
                value = from + (target - from) * spring.progress(at: elapsed)
                velocity = 0
            }
        case let .spring(spring):
            // Semi-implicit Euler in steps of at most 1/480 s: stable for any response the API allows.
            var remaining = dt
            let k = spring.stiffness, c = spring.damping
            while remaining > 0 {
                let h = min(remaining, 1.0 / 480)
                let force = -k * (value - target) - c * velocity
                velocity += force * h
                value += velocity * h
                remaining -= h
            }
            let scale = max(1, abs(target - from))
            if abs(value - target) < 0.001 * scale + 0.0005, abs(velocity) < 0.01 * scale + 0.005 { set(target) }
        }
        return isAnimating
    }
}
