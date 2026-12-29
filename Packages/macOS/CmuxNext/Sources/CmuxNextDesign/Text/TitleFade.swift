public import QuartzCore
import CmuxNextCompat
public import CmuxNextDesignTokens

/// Fades a clipped single-line title and runs its hover marquee.
///
/// It owns one gradient mask on the title layer, present only while the
/// title is clipped (idle titles cost no extra layer). The marquee is one
/// Core Animation keyframe pass on the title's `transform.translation.x`
/// with the same pass inverted on the mask, so the text moves under a mask
/// that stays put. Its start delay is the animation's `beginTime`, so no
/// timer, display link or polling runs in the app, and nothing runs at all
/// once the pass ends. Reduce Motion and `ui.animationSpeed` "off" never
/// start one (`MotionPolicy.marquee(travel:)`).
public final class TitleFade {
    public let textLayer: CALayer
    private let mask = CAGradientLayer()
    public private(set) var geometry: TitleFadeGeometry?
    /// A marquee started and the pointer has not left since. Stays true
    /// after its single pass ends, until `stopMarquee()`.
    public private(set) var isMarqueeActive = false
    /// Re-hover timestamp while a return spring still owns `Self.keyPath`; attached when it finishes.
    private var pendingMarqueeStart: CFTimeInterval?
    private var isFollowing = false
    private(set) var appliedMaskLocations: [CGFloat]?
    /// The motion gate of the title's owner (tabs or sidebar): its marquee
    /// and mask fades obey that category's switch.
    public let gate: MotionGate
    /// The motion policy (speed, Reduce Motion and a live resize of the title's window); tests pin it.
    public lazy var policy: () -> MotionPolicy = { [gate, textLayer] in gate.policy(in: Motion.window(showing: textLayer)) }

    /// Where the marquee has moved the title on screen now; tests pin it (a layer never drawn has no presentation).
    lazy var shownTranslation: () -> CGFloat = { [textLayer] in
        (textLayer.presentation()?.value(forKeyPath: Self.keyPath) as? CGFloat) ?? 0
    }

    static let keyPath = "transform.translation.x"
    /// The leading fade that follows the marquee (`MotionGate.marqueeEdgeAnimation`).
    static let edgeKey = "marquee.edge"

    /// - Parameters:
    ///   - textLayer: The title's text layer.
    ///   - gate: The owner's motion category (`Motion.tabs`, `Motion.sidebar`).
    private static let maskColors: [CGColor] = {
        let clear = CGColor(gray: 0, alpha: 0)
        let opaque = CGColor(gray: 0, alpha: 1)
        return [clear, opaque, opaque, clear, clear]
    }()
    private static let noMaskActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "locations": NSNull(),
        "transform": NSNull(),
    ]

    public init(textLayer: CALayer, gate: MotionGate) {
        self.textLayer = textLayer
        self.gate = gate
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = Self.maskColors
        mask.actions = Self.noMaskActions
    }

    /// Lays out the title. `frame` is its rest frame in the superlayer: the
    /// first glyph at `minX`, `width` equal to `geometry.span`. Call inside
    /// a transaction with actions disabled. `animated` fades the mask stops
    /// (Motion `hover`), for a tab's x appearing over the title's end.
    public func apply(_ geometry: TitleFadeGeometry, frame: CGRect, animated: Bool) {
        stopFollowing()
        let previous = self.geometry
        self.geometry = geometry
        var rest = frame
        rest.size.width = geometry.layerWidth(marquee: isMarqueeActive)
        if textLayer.frame != rest { textLayer.frame = rest }
        guard geometry.isTruncated else {
            // A scrolled title springs back from where it is, as a pointer leaving does
            // (`stopMarquee`); only a layout that does not animate snaps it home.
            if isMarqueeActive { stopMarquee(animated: animated) }
            // A title still sliding home from its marquee keeps the mask until it is back at rest
            // (`stopMarquee` drops it then). Dropped at once, the glyphs left of the first glyph's
            // rest place drew unclipped across the row's padding as they slid back, with no fade
            // (Lawrence 2026-11-16, a sidebar row on hover-out: its controls clear at once, so this
            // layout does not animate while the slide still runs).
            let returning = textLayer.animation(forKey: Self.keyPath) != nil
            guard animated || returning, textLayer.mask === mask else {
                if textLayer.mask != nil { textLayer.mask = nil }
                appliedMaskLocations = nil
                return
            }
            let (x, width) = geometry.maskFrame
            let nextMaskFrame = CGRect(x: x, y: 0, width: width, height: frame.height)
            if mask.frame != nextMaskFrame { mask.frame = nextMaskFrame }
            let open = [0, geometry.leadingPadding / max(1, width), 1, 1, 1].map { NSNumber(value: Double($0)) }
            appliedMaskLocations = nil
            if !animated {
                // A later layout of the same slide finds the stops open, or easing open, already.
                guard mask.locations != open else { return }
                // The end shows at once with the controls that cleared; the leaving glyphs'
                // fade eases back to rest with the slide.
                let shown = (mask.presentation()?.locations ?? mask.locations) ?? open
                let from = shown.count == open.count ? [shown[0], shown[1], 1, 1, 1] : open
                CATransaction.begin()
                CATransaction.setMainCompletion { [weak self] in self?.dropOpenMask() }
                gate.set(mask, "locations", to: open, fade: .hover, from: from)
                CATransaction.commit()
                return
            }
            // The end comes back as the buttons over it fade out: the stops
            // ease open, then the mask goes.
            CATransaction.begin()
            CATransaction.setMainCompletion { [weak self] in self?.dropOpenMask() }
            gate.set(mask, "locations", to: open, fade: .hover)
            CATransaction.commit()
            return
        }
        let (x, width) = geometry.maskFrame
        let nextMaskFrame = CGRect(x: x, y: 0, width: width, height: frame.height)
        if mask.frame != nextMaskFrame { mask.frame = nextMaskFrame }
        let wasMasked = textLayer.mask === mask
        if !wasMasked { textLayer.mask = mask }
        let rawLocations = geometry.maskLocations
        if animated {
            let locations = rawLocations.map { NSNumber(value: Double($0)) }
            if (mask.locations ?? []) != locations {
                // A title that was not clipped starts fully visible.
                let from: [NSNumber]? = wasMasked ? nil : [0, locations[1], 1, 1, 1]
                appliedMaskLocations = nil
                gate.set(mask, "locations", to: locations, fade: .hover, from: from)
            }
        } else if appliedMaskLocations != rawLocations || mask.locations == nil || mask.animation(forKey: "locations") != nil {
            mask.removeAnimation(forKey: "locations")
            mask.locations = rawLocations.map { NSNumber(value: Double($0)) }
            appliedMaskLocations = rawLocations
        }
        if isMarqueeActive, previous?.marqueeTravel != geometry.marqueeTravel {
            // The clip changed under a running pass: start over from rest.
            stopMarquee(animated: false)
            startMarquee()
        }
    }

    /// The title's rest geometry and frame at one width of a moving row (`follow`).
    public struct Sample: Equatable {
        public var geometry: TitleFadeGeometry
        public var frame: CGRect

        public init(geometry: TitleFadeGeometry, frame: CGRect) {
            self.geometry = geometry
            self.frame = frame
        }
    }

    static let followKey = "follow."

    /// Shows the title at `samples` (one per media time in `times`, nil where it hides; the last is the
    /// target) as the row's width moves, the render server going from one to the next each frame, as
    /// a relayout per frame would. The text keeps one width the whole way (its glyphs never stretch or
    /// redraw); the mask carries the clip and the fade. Call inside a transaction with actions
    /// disabled, with no marquee running; `apply` ends it (the row at rest).
    /// `steps`: the samples after which the row changes form (`MotionPath.keyframes`).
    public func follow(_ samples: [Sample?], times: [CFTimeInterval], steps: Set<Int> = []) {
        stopFollowing()
        guard let target = samples.last(where: { $0 != nil }) ?? nil else { return }
        let shown = samples.compactMap(\.self)
        let width = shown.reduce(ceil(target.geometry.textWidth)) { max($0, $1.geometry.span) }
        // Where it hides, a sample holds the nearest shown one (the row hides the title then).
        var last = shown.first ?? target
        let filled = samples.map { sample -> Sample in
            if let sample { last = sample }
            return last
        }
        let height = target.frame.height
        func maskFrame(_ geometry: TitleFadeGeometry) -> CGRect {
            let (x, maskWidth) = geometry.maskFrame
            return CGRect(x: x, y: 0, width: maskWidth, height: height)
        }
        func locations(_ geometry: TitleFadeGeometry) -> [NSNumber] {
            let stops = geometry.isTruncated ? geometry.maskLocations : [0, geometry.leadingPadding / max(1, geometry.leadingPadding + geometry.span), 1, 1, 1]
            return stops.map { NSNumber(value: Double($0)) }
        }
        geometry = target.geometry
        isFollowing = true
        appliedMaskLocations = nil
        let targetFrame = CGRect(x: target.frame.minX, y: target.frame.minY, width: width, height: height)
        if textLayer.frame != targetFrame { textLayer.frame = targetFrame }
        let targetMaskFrame = maskFrame(target.geometry)
        if mask.frame != targetMaskFrame { mask.frame = targetMaskFrame }
        mask.removeAnimation(forKey: "locations")
        mask.locations = locations(target.geometry)
        if textLayer.mask !== mask { textLayer.mask = mask }
        let positions = filled.map { CGPoint(x: $0.frame.minX + width / 2, y: $0.frame.midY) }
        let masks = filled.map { maskFrame($0.geometry) }
        let stops = filled.map { locations($0.geometry) }
        func add(_ keyPath: String, _ values: [Any], to layer: CALayer, changes: Bool) {
            guard changes, let animation = MotionPath.keyframes(keyPath, values: values, times: times, on: layer, steps: steps) else { return }
            layer.add(animation, forKey: Self.followKey + keyPath)
        }
        add("position", positions.map { NSValue(point: $0) }, to: textLayer, changes: Set(positions.map(\.x)).count > 1 || Set(positions.map(\.y)).count > 1)
        add("position", masks.map { NSValue(point: CGPoint(x: $0.midX, y: $0.midY)) }, to: mask, changes: Set(masks.map(\.midX)).count > 1)
        add("bounds.size", masks.map { NSValue(size: $0.size) }, to: mask, changes: Set(masks.map(\.width)).count > 1)
        add("locations", stops, to: mask, changes: Set(stops).count > 1)
    }

    /// Ends a `follow` path (its keyframes come off; the model is the target already).
    public func stopFollowing() {
        guard isFollowing else { return }
        isFollowing = false
        for key in textLayer.animationKeys() ?? [] where key.hasPrefix(Self.followKey) { textLayer.removeAnimation(forKey: key) }
        for key in mask.animationKeys() ?? [] where key.hasPrefix(Self.followKey) { mask.removeAnimation(forKey: key) }
    }

    /// Starts one marquee pass after the hover delay. Returns false when
    /// nothing is clipped, when motion is reduced or off, or when one is
    /// already active.
    @discardableResult
    public func startMarquee() -> Bool {
        guard !isMarqueeActive, let geometry, geometry.isTruncated, textLayer.mask === mask else { return false }
        let now = CACurrentMediaTime()
        guard let animations = marqueeAnimations(for: geometry, now: now, policy: policy()) else { return false }
        isMarqueeActive = true
        setWidth(geometry.layerWidth(marquee: true))
        if textLayer.animation(forKey: Self.keyPath) != nil || mask.animation(forKey: Self.keyPath) != nil {
            pendingMarqueeStart = now
            return true
        }
        attachMarquee(animations)
        return true
    }

    private func marqueeAnimations(for geometry: TitleFadeGeometry, now: CFTimeInterval,
                                   policy: MotionPolicy) -> (text: CAAnimation, counter: CAAnimation, edge: CAAnimation?)? {
        let travel = geometry.marqueeTravel
        let maskNow = mask.convertTime(now, from: nil)
        guard let text = gate.marqueeAnimation(keyPath: Self.keyPath, travel: travel, sign: -1,
                                               now: textLayer.convertTime(now, from: nil), policy: policy),
              let counter = gate.marqueeAnimation(keyPath: Self.keyPath, travel: travel, sign: 1,
                                                  now: maskNow, policy: policy)
        else { return nil }
        // The glyphs that leave on the left fade out over a whole fade length, never cut at the text's edge.
        let rest = geometry.maskLocations.map { NSNumber(value: Double($0)) }
        let scrolled = geometry.scrolledMaskLocations.map { NSNumber(value: Double($0)) }
        let edge = scrolled == rest ? nil : gate.marqueeEdgeAnimation(
            keyPath: "locations", rest: rest, scrolled: scrolled, travel: travel,
            reach: max(geometry.fadeWidth, geometry.leadingPadding), now: maskNow, policy: policy)
        return (text, counter, edge)
    }

    private func attachMarquee(_ animations: (text: CAAnimation, counter: CAAnimation, edge: CAAnimation?)) {
        textLayer.add(animations.text, forKey: Self.keyPath)
        mask.add(animations.counter, forKey: Self.keyPath)
        if let edge = animations.edge { mask.add(edge, forKey: Self.edgeKey) }
    }

    /// Stops the marquee at once. A title caught mid-scroll springs back
    /// from where it is on screen (Motion `disappear`) unless `animated` is
    /// false or movement does not animate.
    public func stopMarquee(animated: Bool = true) {
        guard isMarqueeActive else { return }
        isMarqueeActive = false
        let wasPending = pendingMarqueeStart != nil
        pendingMarqueeStart = nil
        if wasPending, animated, policy().animatesMovement,
           textLayer.animation(forKey: Self.keyPath) != nil || mask.animation(forKey: Self.keyPath) != nil {
            return
        }
        let shown = shownTranslation()
        // The leading fade as drawn now, so it eases back with the text instead of snapping to a hard edge.
        let shownStops = mask.animation(forKey: Self.edgeKey) == nil ? nil : mask.presentation()?.locations
        textLayer.removeAnimation(forKey: Self.keyPath)
        mask.removeAnimation(forKey: Self.keyPath)
        mask.removeAnimation(forKey: Self.edgeKey)
        guard animated, abs(shown) > 0.5, policy().animatesMovement else {
            return restoreWidth()
        }
        CATransaction.begin()
        // The title keeps its full width until it is back at rest, so its
        // end is never cut while it slides back.
        // Home, a title that no longer clips drops its mask (`apply` keeps it for the slide).
        CATransaction.setMainCompletion { [weak self] in self?.finishReturn() }
        gate.set(textLayer, Self.keyPath, to: CGFloat(0), spring: .disappear, from: shown)
        gate.set(mask, Self.keyPath, to: CGFloat(0), spring: .disappear, from: -shown)
        if let shownStops, let rest = mask.locations, shownStops != rest {
            gate.set(mask, "locations", to: rest, fade: .hover, from: shownStops)
        }
        CATransaction.commit()
    }

    private func finishReturn() {
        guard textLayer.animation(forKey: Self.keyPath) == nil, mask.animation(forKey: Self.keyPath) == nil else { return }
        if let startedAt = pendingMarqueeStart {
            pendingMarqueeStart = nil
            let now = CACurrentMediaTime()
            if isMarqueeActive, let geometry, geometry.isTruncated, textLayer.mask === mask,
               let animations = marqueeAnimations(for: geometry, now: now, policy: policy()) {
                let elapsed = max(0, now - startedAt)
                let textNow = textLayer.convertTime(now, from: nil)
                let maskNow = mask.convertTime(now, from: nil)
                animations.text.beginTime = max(textNow, animations.text.beginTime - elapsed)
                animations.counter.beginTime = max(maskNow, animations.counter.beginTime - elapsed)
                if let edge = animations.edge { edge.beginTime = max(maskNow, edge.beginTime - elapsed) }
                attachMarquee(animations)
                return
            }
            isMarqueeActive = false
        }
        restoreWidth()
        dropOpenMask()
    }

    /// Drops the mask an unclipped title eased open, unless it clips again or still moves under it: the
    /// slide home and the stops easing open each call this as they end, and the last one drops it.
    private func dropOpenMask() {
        guard geometry?.isTruncated == false, textLayer.mask === mask,
              textLayer.animation(forKey: Self.keyPath) == nil, mask.animation(forKey: "locations") == nil else { return }
        textLayer.mask = nil
        appliedMaskLocations = nil
    }

    private func restoreWidth() {
        guard !isMarqueeActive, textLayer.animation(forKey: Self.keyPath) == nil, let geometry else { return }
        setWidth(geometry.layerWidth(marquee: false))
    }

    private func setWidth(_ width: CGFloat) {
        guard textLayer.bounds.width != width else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var frame = textLayer.frame
        frame.size.width = width
        textLayer.frame = frame
        CATransaction.commit()
    }
}
