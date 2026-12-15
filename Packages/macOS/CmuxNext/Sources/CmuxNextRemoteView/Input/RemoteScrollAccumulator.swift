public import AppKit

/// Turns AppKit scroll deltas into scroll events in hundredths, carrying
/// the sub-hundredth remainder so a slow trackpad gesture is not lost to
/// rounding: a new gesture (`began`, `mayBegin`, or the first momentum event)
/// drops the previous remainder, and an end drops it after the event.
/// `addPhased` also carries the raw phase bits for a host that posts them
/// (`input.scroll_phase`); `add` makes the plain `.scroll` of the wire
/// without phases, where momentum events are sent like the gesture (the host
/// sees one smooth stream; the viewer's momentum curve is kept).
public nonisolated struct RemoteScrollAccumulator: Sendable, Equatable {
    private var remainderX = 0.0
    private var remainderY = 0.0

    public init() {}

    /// One scroll event. `precise` deltas are points, else lines. Deltas
    /// follow AppKit's sign (positive = content moves down/right, the
    /// "natural" setting already applied by the system).
    public mutating func add(
        deltaX: Double, deltaY: Double, precise: Bool,
        phase: NSEvent.Phase, momentumPhase: NSEvent.Phase
    ) -> RemoteInputEvent? {
        let (dx, dy) = advance(deltaX: deltaX, deltaY: deltaY, phase: phase, momentumPhase: momentumPhase)
        guard dx != 0 || dy != 0 else { return nil }
        return .scroll(dx: dx, dy: dy, precise: precise)
    }

    /// One scroll event for a host that takes phases (`input.scroll_phase`):
    /// the hundredths `add` would send, with the raw `NSEvent.Phase` bits of
    /// the gesture and its momentum. An event with a phase is sent even when
    /// it moves nothing, so the host sees every begin, end and momentum
    /// change (it decides what to post); nil only for a phaseless event (a
    /// wheel) that moves nothing.
    public mutating func addPhased(
        deltaX: Double, deltaY: Double, precise: Bool,
        phase: NSEvent.Phase, momentumPhase: NSEvent.Phase
    ) -> RemoteInputEvent? {
        let (dx, dy) = advance(deltaX: deltaX, deltaY: deltaY, phase: phase, momentumPhase: momentumPhase)
        guard dx != 0 || dy != 0 || !phase.isEmpty || !momentumPhase.isEmpty else { return nil }
        return .scrollPhased(dx: dx, dy: dy, precise: precise,
                             phase: UInt8(truncatingIfNeeded: phase.rawValue),
                             momentum: UInt8(truncatingIfNeeded: momentumPhase.rawValue))
    }

    /// Whole hundredths of this event, clamped to the wire's range; the rest carries.
    private mutating func advance(
        deltaX: Double, deltaY: Double, phase: NSEvent.Phase, momentumPhase: NSEvent.Phase
    ) -> (Int32, Int32) {
        if phase.contains(.began) || momentumPhase.contains(.began) || phase.contains(.mayBegin) {
            remainderX = 0
            remainderY = 0
        }
        let x = deltaX * 100 + remainderX
        let y = deltaY * 100 + remainderY
        let dx = x.rounded(.towardZero)
        let dy = y.rounded(.towardZero)
        remainderX = x - dx
        remainderY = y - dy
        if phase.contains(.ended) || phase.contains(.cancelled) || momentumPhase.contains(.ended) {
            remainderX = 0
            remainderY = 0
        }
        return (Self.clamp(dx), Self.clamp(dy))
    }

    private static func clamp(_ value: Double) -> Int32 {
        Int32(max(Double(Int32.min), min(Double(Int32.max), value)))
    }
}
