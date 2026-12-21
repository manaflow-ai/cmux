import Foundation

/// Where a scroll delta comes from (the Mac's `NSEvent.phase` and `momentumPhase`).
public enum ListScrollPhase: Sendable {
    /// Fingers on the trackpad: past an edge the content follows with resistance (the rubber band).
    case gesture
    /// The system's momentum after the fingers lift: past an edge it is damped hard, then springs back.
    case momentum
    /// A mouse wheel's line steps: clamped, no rubber band.
    case wheel
    /// The gesture or its momentum ended: an overscrolled list springs back.
    case ended
}

/// The Mac's scroll physics without an NSScrollView: the system's own deltas and momentum (the trackpad's
/// events carry them), a rubber band past either edge, a spring back, and animated scrolls to a row. The phone
/// uses UIScrollView's physics instead (`MetalListView` for iOS).
public struct ListScroller: Sendable {
    public private(set) var offset: Double = 0
    public var contentHeight: Double = 0 { didSet { clampIfIdle() } }
    public var viewportHeight: Double = 0 { didSet { clampIfIdle() } }
    public var elastic = true
    private var settle = ListAnimatedValue(0)
    private var settling = false
    private var interacting = false

    public init() {}

    public var minOffset: Double { 0 }
    public var maxOffset: Double { max(0, contentHeight - viewportHeight) }
    public var clampedOffset: Double { min(max(offset, minOffset), maxOffset) }
    /// Points past the nearest edge (negative above the top).
    public var overscroll: Double { offset - clampedOffset }
    public var isAnimating: Bool { settling }

    /// Applies one event's delta (positive moves the content up, toward the end of the list).
    public mutating func scroll(by delta: Double, phase: ListScrollPhase, now: Double, spring: ListSpring) {
        switch phase {
        case .ended:
            interacting = false
            springBackIfNeeded(now: now, spring: spring)
            return
        case .wheel:
            settling = false
            offset = min(max(offset + delta, minOffset), maxOffset)
            return
        case .gesture, .momentum:
            settling = false
            interacting = true
            guard elastic else {
                offset = min(max(offset + delta, minOffset), maxOffset)
                return
            }
            let over = overscroll
            let outward = (over < 0 && delta < 0) || (over > 0 && delta > 0)
            if outward || (over == 0 && (offset + delta < minOffset || offset + delta > maxOffset)) {
                // Resistance grows with the distance past the edge (AppKit's feel: about half speed at the edge,
                // a tenth a third of a screen past it); momentum is damped harder and stops at a sixth of a screen.
                let limit = max(1, viewportHeight)
                let past = abs(over) / limit
                var factor = 0.5 / (1 + past * 12)
                if phase == .momentum { factor *= 0.35 }
                let inside = over == 0 ? (delta > 0 ? maxOffset - offset : minOffset - offset) : 0
                offset += inside + (delta - inside) * factor
                if phase == .momentum {
                    let cap = limit / 6
                    offset = min(max(offset, minOffset - cap), maxOffset + cap)
                }
            } else {
                offset += delta
            }
        }
    }

    /// Moves to `target` (clamped), along `spring` when animated.
    public mutating func scroll(to target: Double, animated: Bool, now: Double, spring: ListSpring) {
        let clamped = min(max(target, minOffset), maxOffset)
        guard animated else {
            settling = false
            offset = clamped
            return
        }
        settle.set(offset)
        settle.animate(to: clamped, curve: .spring(spring), now: now)
        settling = settle.isAnimating
    }

    /// Sets the offset as a UIScrollView reports it (past an edge during its rubber band), no physics.
    public mutating func setOffset(_ value: Double) {
        settling = false
        offset = value
    }

    /// Moves by `delta` with no physics (anchoring after rows above the viewport change height, autoscroll).
    public mutating func shift(by delta: Double) {
        offset += delta
        if settling { settle.set(offset); settling = false }
        if !interacting { offset = min(max(offset, minOffset), maxOffset) }
    }

    public mutating func step(now: Double) {
        guard settling else { return }
        settling = settle.step(to: now)
        offset = settle.value
    }

    private mutating func springBackIfNeeded(now: Double, spring: ListSpring) {
        guard overscroll != 0 else { return }
        settle.set(offset)
        settle.animate(to: clampedOffset, curve: .spring(spring), now: now)
        settling = true
    }

    private mutating func clampIfIdle() {
        if !interacting && !settling { offset = min(max(offset, minOffset), maxOffset) }
    }
}
