#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
import CmuxNextDesignTokens

extension NSEvent {
    /// A pixel scroll at `base`, a point in `window`'s base coordinates, addressed to `window` like the window server
    /// addresses a real one (`debug.mouse` scrolls: the layout's window or a Chromium page window). `phase` (`began`,
    /// `changed`, `ended`) makes it a trackpad gesture event: continuous (precise deltas) with that scroll phase (R99
    /// swipes). `flags` are the modifier keys held (NSEvent's flag bits are CGEvent's).
    /// The event's numbers (rounded wheel deltas, the phase's code, the Quartz location) are cmux-design-core's
    /// `window.syntheticScroll` (`src/window/diagnostics.rs`).
    public static func syntheticScroll(atBase base: NSPoint, in window: NSWindow, dx: Double, dy: Double, phase: String? = nil,
                                       flags: NSEvent.ModifierFlags = []) -> NSEvent? {
        let screen = window.convertPoint(toScreen: base)
        let request = SyntheticScrollRequest(screen: .init(x: screen.x, y: screen.y),
                                             primaryHeight: NSScreen.screens.first?.frame.height ?? 0, dx: dx, dy: dy, phase: phase)
        guard let plan: SyntheticScrollRequest.Plan = DesignCore().call("window.syntheticScroll", request),
              let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                               wheel1: plan.wheel1, wheel2: plan.wheel2, wheel3: 0) else { return nil }
        cg.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        if let value = plan.phase {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: value)
            cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: dx)
            cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
        }
        cg.location = CGPoint(x: plan.location.x, y: plan.location.y)
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        return NSEvent(cgEvent: cg)
    }
}

/// `window.syntheticScroll`'s wire shapes.
private nonisolated struct SyntheticScrollRequest: Encodable, Sendable {
    nonisolated struct Point: Codable, Sendable {
        var x, y: Double
    }

    nonisolated struct Plan: Decodable, Sendable {
        var wheel1, wheel2: Int32
        var phase: Int64?
        var location: Point
    }

    var screen: Point
    var primaryHeight: Double
    var dx, dy: Double
    var phase: String?
}
#endif
