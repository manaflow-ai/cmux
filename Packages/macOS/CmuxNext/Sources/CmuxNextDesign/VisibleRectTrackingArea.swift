public import AppKit

extension NSView {
    /// ``keepVisibleRectTrackingArea(_:options:)`` (ChromeHover.swift) for a view whose area comes and goes: kept
    /// while `enabled`, removed (and `slot` cleared) while not. A popup row that is not interactive, a palette click
    /// view that does not highlight, a tab strip a pane's pointer area serves.
    ///
    /// AppKit keeps an `.inVisibleRect` area's rect equal to the visible rect itself and calls
    /// `updateTrackingAreas()` on every view whose visible rect moved, each frame of a scroll, a live resize or a
    /// divider drag; rebuilding the area there was per-frame churn for nothing (Leo, 2026-12-15: "i also just really
    /// want us at 120hz!!!"; `cmux-bench native-120` counts the calls per class). Areas the view did not put in
    /// `slot` (AppKit's tool-tip areas) are left alone.
    public func keepVisibleRectTrackingArea(_ slot: inout NSTrackingArea?, options: NSTrackingArea.Options, enabled: Bool) {
        if enabled {
            keepVisibleRectTrackingArea(&slot, options: options)
        } else if let area = slot {
            removeTrackingArea(area)
            slot = nil
        }
    }
}
