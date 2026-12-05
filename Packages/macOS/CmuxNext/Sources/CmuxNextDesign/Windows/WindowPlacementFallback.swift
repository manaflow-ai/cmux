public import AppKit

/// Keeps restored windows on screen and on their own display: the saved frame on today's
/// displays (`WindowPlacement.restoredFrame`, #25568, #74725).
@MainActor public struct WindowPlacementFallback {
    public init() {}
    /// `frame` saved on display `display` (whose frame was then `displayFrame`), placed on today's displays.
    public static func visible(_ frame: CGRect, display: String?, displayFrame: CGRect? = nil) -> CGRect {
        let screens = NSScreen.screens.map { (id: displayID(of: $0), frame: $0.frame, visible: $0.visibleFrame) }
        return WindowPlacement.restoredFrame(frame, display: display, displayFrame: displayFrame, screens: screens)
    }

    /// Stable id of the display showing `screen` (survives reconnects).
    public static func displayID(of screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }
}
