#if canImport(QuartzCore)
import Foundation
public import QuartzCore

/// The spinner's drawing, in one of the ``CmuxSpinnerStyle``s: Core Animation layers and animations
/// that the render server runs, so a busy main thread never stalls a spinner and a shown spinner costs
/// the app no per-frame work. Every animation's phase is Unix time mod its cycle, so every spinner in
/// the process, and the Mac app's (CmuxNextDesign `SpinnerClock`), sits at the same moment of its loop.
///
/// Every animation key starts with ``keyPrefix``, so code that looks for other animations in flight
/// (a list's rows settling) can tell a spinner's loop from them.
public final class CmuxSpinnerLayer: CALayer {
    /// Share of the circle the classic arc covers (CmuxNextDesign `StatusIndicatorTunables.arcLength`).
    public static let arcLength: CGFloat = 0.72
    /// The prefix of every spinner animation's key.
    public static let keyPrefix = "cmux.spinner."
    /// The key of the turn (the classic and arc styles' rotation).
    public static let turnKey = "cmux.spinner.turn"
    /// The key of the Reduce Motion breathing (opacity only).
    public static let breatheKey = "cmux.spinner.breathe"
    /// `-cmux-stills` (a screenshot run that compares its stills with a base run's): every spinner
    /// holds still at its rest frame, so a still never catches a different frame of the loop.
    public static let holdsStill = ProcessInfo.processInfo.arguments.contains("-cmux-stills")

    /// The ink.
    public var tint: CGColor? {
        didSet { applyTint() }
    }

    /// One turn's length (the shared period unless a test passes its own); each style's cycles derive from it.
    public var period = CmuxSpinnerPeriod() {
        didSet { if wantsMotion { animate(true) } }
    }

    /// How it draws; changing it rebuilds the layers and keeps it moving if it was.
    public var spinnerStyle: CmuxSpinnerStyle = .standard {
        didSet {
            guard spinnerStyle != oldValue else { return }
            build()
            setNeedsLayout()
            if wantsMotion { animate(true) }
        }
    }

    /// Reduce Motion: no turning, no travel, no scaling; a style that would move instead fades its
    /// ink slowly (a dissolve, which Reduce Motion keeps), and the classic arc holds still.
    public var reducesMotion = false {
        didSet { if reducesMotion != oldValue, wantsMotion { animate(true) } }
    }

    /// Whether any spinner animation runs (false while stopped).
    public var isTurning: Bool { Self.hasSpinnerAnimation(self) }

    /// Whether the host asked it to move (``animate(_:)``).
    private var wantsMotion = false
    /// Turns (arc, classic) or holds the parts.
    private let spin = CALayer()
    /// The current style's parts.
    private var parts = Parts()

    private struct Parts {
        /// The stroked shape that moves (arc, classic, chevron's runner).
        var stroke: CAShapeLayer?
        /// The faint full shape under it (arc's ring, chevron's outline).
        var track: CAShapeLayer?
        /// Dots and spokes: one drawn instance, repeated.
        var replicator: CAReplicatorLayer?
        var instance: CAShapeLayer?
    }

    override public init() {
        super.init()
        addSublayer(spin)
        build()
    }

    /// A copy Core Animation makes (a presentation layer): it draws nothing of its own.
    override public init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? CmuxSpinnerLayer {
            tint = other.tint
            period = other.period
            spinnerStyle = other.spinnerStyle
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    // MARK: - Building

    private func build() {
        spin.sublayers?.forEach { $0.removeFromSuperlayer() }
        spin.removeAllAnimations()
        parts = Parts()
        switch spinnerStyle {
        case .classic:
            let arc = Self.strokeLayer()
            arc.strokeEnd = Self.arcLength
            spin.addSublayer(arc)
            parts.stroke = arc
        case .arc:
            let track = Self.strokeLayer()
            track.opacity = Float(Self.trackOpacity)
            let arc = Self.strokeLayer()
            spin.addSublayer(track)
            spin.addSublayer(arc)
            parts.track = track
            parts.stroke = arc
        case .chevron:
            let track = Self.strokeLayer()
            track.opacity = Float(Self.trackOpacity + 0.06)
            track.lineJoin = .round
            let runner = Self.strokeLayer()
            runner.lineJoin = .round
            spin.addSublayer(track)
            spin.addSublayer(runner)
            parts.track = track
            parts.stroke = runner
        case .dots, .spokes:
            let replicator = CAReplicatorLayer()
            let instance = CAShapeLayer()
            replicator.addSublayer(instance)
            spin.addSublayer(replicator)
            parts.replicator = replicator
            parts.instance = instance
        }
        applyTint()
        showRest()
    }

    private static func strokeLayer() -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.fillColor = nil
        layer.lineCap = .round
        return layer
    }

    private func applyTint() {
        // No implicit fade of the ink on a theme change.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        parts.stroke?.strokeColor = tint
        parts.track?.strokeColor = tint
        parts.instance?.fillColor = tint
        CATransaction.commit()
    }

    override public func layoutSublayers() {
        super.layoutSublayers()
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        // No implicit animation of a path or frame when the host resizes.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let box = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        spin.bounds = CGRect(origin: .zero, size: box.size)
        spin.position = CGPoint(x: box.midX, y: box.midY)
        let local = spin.bounds
        let geometry = Self.geometry(style: spinnerStyle, side: side)
        for layer in [parts.stroke, parts.track].compactMap({ $0 }) {
            layer.frame = local
            layer.lineWidth = geometry.line
        }
        switch spinnerStyle {
        case .classic:
            parts.stroke?.path = CGPath(ellipseIn: local.insetBy(dx: geometry.line / 2, dy: geometry.line / 2), transform: nil)
        case .arc:
            parts.track?.path = CGPath(ellipseIn: local.insetBy(dx: geometry.line / 2, dy: geometry.line / 2), transform: nil)
            parts.stroke?.path = Self.circleLaps(in: local, inset: geometry.line / 2, laps: 2)
        case .chevron:
            let outline = Self.chevron(in: local, inset: geometry.line / 2)
            parts.track?.path = outline
            let twice = CGMutablePath()
            twice.addPath(outline)
            twice.addPath(outline)
            parts.stroke?.path = twice
        case .dots:
            guard let replicator = parts.replicator, let dot = parts.instance else { break }
            let d = geometry.dot
            let gap = d * Self.dotGapRatio
            let row = 3 * d + 2 * gap
            replicator.frame = local
            replicator.instanceCount = 3
            replicator.instanceTransform = CATransform3DMakeTranslation(d + gap, 0, 0)
            dot.frame = CGRect(x: (side - row) / 2, y: (side - d) / 2, width: d, height: d)
            dot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: d, height: d), transform: nil)
        case .spokes:
            guard let replicator = parts.replicator, let spoke = parts.instance else { break }
            let w = geometry.line
            let length = side * Self.spokeLength
            replicator.frame = local
            replicator.instanceCount = Self.spokeCount
            // The first spoke (the head, full ink) points to the top of the screen; each next one
            // sits a step counterclockwise, fainter: the trail behind a head that steps clockwise.
            #if os(macOS)
            let step = 2 * CGFloat.pi / CGFloat(Self.spokeCount)
            let y = side - length
            #else
            let step = -2 * CGFloat.pi / CGFloat(Self.spokeCount)
            let y: CGFloat = 0
            #endif
            replicator.instanceTransform = CATransform3DMakeRotation(step, 0, 0, 1)
            spoke.frame = CGRect(x: (side - w) / 2, y: y, width: w, height: length)
            spoke.path = CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: length),
                                cornerWidth: w / 2, cornerHeight: w / 2, transform: nil)
        }
        CATransaction.commit()
    }

    // MARK: - Shapes and measures

    /// The faint track's share of the ink.
    static let trackOpacity: CGFloat = 0.16
    /// The dots' gap, in dot widths.
    static let dotGapRatio: CGFloat = 0.75
    /// Spokes round the circle, and each spoke's length as a share of the side (ListRefreshIndicator's
    /// wheel: 8 ticks from 20% to 44% of the side, round-capped).
    static let spokeCount = 8
    static let spokeLength: CGFloat = 0.36

    struct Geometry: Equatable {
        /// Stroke width (classic, arc, chevron) or spoke width.
        var line: CGFloat
        /// A dot's diameter.
        var dot: CGFloat
    }

    static func geometry(style: CmuxSpinnerStyle, side: CGFloat) -> Geometry {
        switch style {
        case .classic: Geometry(line: lineWidth(side: side), dot: 0)
        // Thinner than the classic: SF Symbols' regular weight at the same size, never a hairline.
        case .arc: Geometry(line: max(1.25, side / 11), dot: 0)
        case .chevron: Geometry(line: max(1.2, side / 13), dot: 0)
        case .dots: Geometry(line: 0, dot: max(2.5, side * 0.2))
        case .spokes: Geometry(line: max(1.5, side * 0.123), dot: 0)
        }
    }

    /// The classic stroke width at a side: CmuxNextDesign's 1.5 pt at its 12 pt marks, thicker as it grows.
    static func lineWidth(side: CGFloat) -> CGFloat { max(1.5, side / 8) }

    /// A circle drawn `laps` times from the top, clockwise on screen, so a stroke can run past the
    /// first lap's end and keep going (iOS layers run y-down, macOS layers y-up).
    static func circleLaps(in rect: CGRect, inset: CGFloat, laps: Int) -> CGPath {
        let path = CGMutablePath()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(0, min(rect.width, rect.height) / 2 - inset)
        let full = 2 * CGFloat.pi * CGFloat(laps)
        #if os(macOS)
        path.addArc(center: center, radius: radius, startAngle: .pi / 2, endAngle: .pi / 2 - full, clockwise: true)
        #else
        path.addArc(center: center, radius: radius, startAngle: -.pi / 2, endAngle: -.pi / 2 + full, clockwise: false)
        #endif
        return path
    }

    /// The cmux chevron (`web/public/cmux-icon.svg`: M91 65 L179 128 L91 191 L91 151 L139 128 L91 105 Z),
    /// its bounds 88 by 126, centered in `rect` at 86% of its height, starting at the tip.
    static func chevron(in rect: CGRect, inset: CGFloat) -> CGPath {
        let w: CGFloat = 88, h: CGFloat = 126
        let target = rect.insetBy(dx: inset, dy: inset)
        let scale = min(target.width / w, target.height * 0.86 / h)
        // Optical centre: the chevron's mass sits left of its box, so nudge it right a little.
        let ox = target.midX - w * scale / 2 + w * scale * 0.06, oy = target.midY - h * scale / 2
        #if os(macOS)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + (x - 91) * scale, y: oy + (191 - y) * scale) }
        #else
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + (x - 91) * scale, y: oy + (y - 65) * scale) }
        #endif
        let path = CGMutablePath()
        path.move(to: p(179, 128))
        path.addLine(to: p(91, 191))
        path.addLine(to: p(91, 151))
        path.addLine(to: p(139, 128))
        path.addLine(to: p(91, 105))
        path.addLine(to: p(91, 65))
        path.closeSubpath()
        return path
    }

    // MARK: - Motion

    /// Starts or stops the style's loop. Under ``reducesMotion`` a style fades instead of moving
    /// (the classic arc holds still); under ``holdsStill`` every style holds its rest frame.
    public func animate(_ on: Bool) {
        wantsMotion = on
        removeSpinnerAnimations()
        showRest()
        guard on, !Self.holdsStill else { return }
        let now = CACurrentMediaTime()
        if reducesMotion {
            guard spinnerStyle != .classic else { return }
            // A dissolve, no movement: the ink falls to 45% and back once per period.
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 1
            breathe.toValue = 0.45
            breathe.duration = period.seconds / 2
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            add(breathe, to: spin, key: Self.breatheKey, cycle: period.seconds, now: now)
            return
        }
        for (target, key, animation) in Self.loop(style: spinnerStyle, period: period) {
            let layer: CALayer?
            switch target {
            case .spin: layer = spin
            case .stroke: layer = parts.stroke
            case .instance: layer = parts.instance
            }
            guard let layer else { continue }
            add(animation, to: layer, key: key, cycle: animation.duration * (animation.autoreverses ? 2 : 1), now: now)
        }
        if spinnerStyle == .dots, let replicator = parts.replicator {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            replicator.instanceDelay = Self.instanceDelay(style: spinnerStyle, period: period)
            replicator.instanceAlphaOffset = 0
            CATransaction.commit()
        }
    }

    /// The old name: starts or stops the loop.
    public func turn(_ on: Bool) { animate(on) }

    enum Target { case spin, stroke, instance }

    /// Each style's loop, as (layer, key, animation); every animation repeats forever.
    static func loop(style: CmuxSpinnerStyle, period: CmuxSpinnerPeriod) -> [(Target, String, CAAnimation)] {
        let seconds = period.seconds
        switch style {
        case .classic:
            return [(.spin, turnKey, turnAnimation(period: period))]
        case .arc:
            // The head runs ahead and the tail catches up, each one lap per cycle on a two-lap path,
            // so the arc grows from 8% to 68% of the ring and back with no jump at the seam; the
            // ring itself turns once per period under it.
            let cycle = seconds * 0.75
            let ease = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
            let head = CAKeyframeAnimation(keyPath: "strokeEnd")
            head.values = [0.08 / 2, 0.76 / 2, 1.08 / 2]
            head.keyTimes = [0, 0.5, 1]
            head.timingFunctions = [ease, ease]
            let tail = CAKeyframeAnimation(keyPath: "strokeStart")
            tail.values = [0.0, 0.08 / 2, 1.0 / 2]
            tail.keyTimes = [0, 0.5, 1]
            tail.timingFunctions = [ease, ease]
            let group = CAAnimationGroup()
            group.animations = [head, tail]
            group.duration = cycle
            group.repeatCount = .infinity
            group.isRemovedOnCompletion = false
            return [(.spin, turnKey, turnAnimation(period: period)), (.stroke, "cmux.spinner.arc", group)]
        case .chevron:
            // A third of the outline runs round it once per period, on a two-lap path.
            let runner = CAAnimationGroup()
            let start = CABasicAnimation(keyPath: "strokeStart")
            start.fromValue = 0
            start.toValue = 0.5
            let end = CABasicAnimation(keyPath: "strokeEnd")
            end.fromValue = 0.32 / 2
            end.toValue = 0.5 + 0.32 / 2
            runner.animations = [start, end]
            runner.duration = seconds
            runner.repeatCount = .infinity
            runner.isRemovedOnCompletion = false
            return [(.stroke, "cmux.spinner.chevron", runner)]
        case .dots:
            // Each dot rises to full ink and a touch larger, then rests; the next follows 1/6 cycle later.
            let cycle = seconds * 0.7
            let ink = CAKeyframeAnimation(keyPath: "opacity")
            ink.values = [0.28, 1, 0.28, 0.28]
            ink.keyTimes = [0, 0.28, 0.62, 1]
            let size = CAKeyframeAnimation(keyPath: "transform.scale")
            size.values = [0.86, 1, 0.86, 0.86]
            size.keyTimes = [0, 0.28, 0.62, 1]
            let ease = CAMediaTimingFunction(name: .easeInEaseOut)
            ink.timingFunctions = [ease, ease, ease]
            size.timingFunctions = [ease, ease, ease]
            let group = CAAnimationGroup()
            group.animations = [ink, size]
            group.duration = cycle
            group.repeatCount = .infinity
            group.isRemovedOnCompletion = false
            return [(.instance, "cmux.spinner.dots", group)]
        case .spokes:
            // The wheel, its head darkest, steps one spoke clockwise at a time, a turn a second (half
            // the period), as UIActivityIndicatorView and the list's refresh wheel do.
            #if os(macOS)
            let sign: CGFloat = -1
            #else
            let sign: CGFloat = 1
            #endif
            let step = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            step.values = (0 ... spokeCount).map { sign * CGFloat($0) / CGFloat(spokeCount) * 2 * .pi }
            step.calculationMode = .discrete
            step.duration = seconds / 2
            step.repeatCount = .infinity
            step.isRemovedOnCompletion = false
            return [(.spin, "cmux.spinner.spokes", step)]
        }
    }

    /// The replicated instances' stagger.
    static func instanceDelay(style: CmuxSpinnerStyle, period: CmuxSpinnerPeriod) -> CFTimeInterval {
        switch style {
        case .dots: period.seconds * 0.7 / 6
        default: 0
        }
    }

    /// One clockwise turn per `period`, repeating. iOS layers run y-down, macOS layers y-up, so the
    /// same on-screen direction is a positive angle on one and a negative one on the other.
    static func turnAnimation(period: CmuxSpinnerPeriod) -> CABasicAnimation {
        // motion: allow the hosts pass reducesMotion; a spinner is a loop, not a transition
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        #if os(macOS)
        spin.toValue = -2 * CGFloat.pi
        #else
        spin.toValue = 2 * CGFloat.pi
        #endif
        spin.duration = period.seconds
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        return spin
    }

    /// Adds `animation` on the shared clock: begun at the media time that puts its phase at Unix
    /// time mod `cycle`, a whole cycle earlier still so a replicator's later instances have begun too.
    private func add(_ animation: CAAnimation, to layer: CALayer, key: String, cycle: CFTimeInterval, now: CFTimeInterval) {
        let begin = Self.beginTime(period: CmuxSpinnerPeriod(seconds: cycle), mediaTime: now) - cycle
        animation.beginTime = layer.convertTime(begin, from: nil)
        animation.fillMode = .both
        layer.add(animation, forKey: key)
    }

    /// The still frame: what Reduce Motion's classic arc, a stopped spinner and `-cmux-stills` show.
    private func showRest() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rest = Self.rest(style: spinnerStyle)
        parts.stroke?.strokeStart = rest.start
        parts.stroke?.strokeEnd = rest.end
        parts.instance?.opacity = rest.instanceOpacity
        parts.replicator?.instanceAlphaOffset = rest.alphaOffset
        parts.replicator?.instanceDelay = 0
        CATransaction.commit()
    }

    struct Rest: Equatable {
        var start: CGFloat = 0
        var end: CGFloat = 1
        var instanceOpacity: Float = 1
        var alphaOffset: Float = 0
    }

    /// Each style at rest: a part arc, the dots and spokes in a falling ramp of ink (the spokes' is
    /// the wheel itself, which keeps it while it steps).
    static func rest(style: CmuxSpinnerStyle) -> Rest {
        switch style {
        case .classic: Rest(start: 0, end: arcLength)
        case .arc: Rest(start: 0, end: 0.3 / 2)
        case .chevron: Rest(start: 0, end: 0.32 / 2)
        // A replicator's alpha offset adds to each later instance's alpha, clamped to 0...1: the
        // first instance is full ink and the rest fall from it.
        case .dots: Rest(instanceOpacity: 1, alphaOffset: -0.3)
        case .spokes: Rest(instanceOpacity: 1, alphaOffset: -0.12)
        }
    }

    private func removeSpinnerAnimations() {
        for layer in [self, spin, parts.stroke, parts.instance].compactMap({ $0 }) {
            for key in layer.animationKeys() ?? [] where key.hasPrefix(Self.keyPrefix) {
                layer.removeAnimation(forKey: key)
            }
        }
    }

    private static func hasSpinnerAnimation(_ layer: CALayer) -> Bool {
        if layer.animationKeys()?.contains(where: { $0.hasPrefix(keyPrefix) }) == true { return true }
        return layer.sublayers?.contains(where: hasSpinnerAnimation) ?? false
    }

    /// Unix time minus media time, read once per process: the media clock stops while the device
    /// sleeps and Unix time does not, so one offset keeps every spinner of the process in one phase.
    private static let processEpoch: TimeInterval = Date().timeIntervalSince1970 - CACurrentMediaTime()

    /// The media time a loop of `period` must begin at for its phase now to be Unix time mod `period`.
    static func beginTime(period: CmuxSpinnerPeriod, mediaTime: CFTimeInterval,
                          unixTime: TimeInterval? = nil) -> CFTimeInterval {
        period.turnBegan(mediaTime: mediaTime, unixTime: unixTime ?? mediaTime + processEpoch)
    }
}
#endif
