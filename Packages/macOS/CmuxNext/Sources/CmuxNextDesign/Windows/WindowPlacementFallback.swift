public import AppKit

/// Keeps restored windows on screen: the saved frame on today's displays
/// (`WindowPlacement.restoredFrame`, #25568).
@MainActor public struct WindowPlacementFallback {
    public init() {}
    public static func visible(_ frame: CGRect, display: String?) -> CGRect {
        let screens = NSScreen.screens.map { (id: displayID(of: $0), visible: $0.visibleFrame) }
        return WindowPlacement.restoredFrame(frame, display: display, screens: screens)
    }

    /// Stable id of the display showing `screen` (survives reconnects).
    public static func displayID(of screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// The screen `frame` belongs on: `preferred` when non-nil, else the screen with the largest
    /// intersection with `frame`, else the screen whose center is nearest `frame`'s center. Used
    /// when a window may already be ordered out (`window.screen` can be nil after `orderOut`).
    public static func screen(for frame: CGRect, preferred: NSScreen?) -> NSScreen? {
        if let preferred { return preferred }
        let screens = NSScreen.screens
        guard let index = screenIndex(for: frame, in: screens.map(\.frame)) else { return NSScreen.main }
        return screens[index]
    }

    /// The screen to constrain `frame` against: the screen with the largest overlap with `frame`
    /// (else nearest center), falling back to `fallback` only when no screens are reported. Prevents
    /// an offscreen or edge-overhanging window on a secondary display from being constrained against
    /// Display 0 or an adjacent display.
    public static func screenContaining(_ frame: CGRect, fallback: NSScreen?) -> NSScreen? {
        screen(for: frame, preferred: nil) ?? fallback
    }

    /// Pure screen selection for `frame` across display frames: largest overlap, else nearest center.
    public nonisolated static func screenIndex(for frame: CGRect, in displayFrames: [CGRect]) -> Int? {
        guard !displayFrames.isEmpty else { return nil }
        let area = { (rect: CGRect) -> CGFloat in
            let hit = rect.intersection(frame)
            return hit.isNull ? 0 : hit.width * hit.height
        }
        if let best = displayFrames.indices.max(by: { area(displayFrames[$0]) < area(displayFrames[$1]) }),
           area(displayFrames[best]) > 0 {
            return best
        }
        let cx = frame.midX, cy = frame.midY
        return displayFrames.indices.min { a, b in
            let da = (displayFrames[a].midX - cx) * (displayFrames[a].midX - cx) + (displayFrames[a].midY - cy) * (displayFrames[a].midY - cy)
            let db = (displayFrames[b].midX - cx) * (displayFrames[b].midX - cx) + (displayFrames[b].midY - cy) * (displayFrames[b].midY - cy)
            return da < db
        }
    }
}
