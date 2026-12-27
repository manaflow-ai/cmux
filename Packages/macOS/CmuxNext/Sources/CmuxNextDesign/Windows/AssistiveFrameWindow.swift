public import AppKit

/// A window that takes a size or place an assistive app sets at once. Once an app has turned on
/// `AXEnhancedUserInterface` (VoiceOver, Computer Use drivers such as cua-driver), AppKit animates such a set through
/// the window's animator for about 0.1 s while it already reports the new frame: the window server still has the old
/// bounds when the set returns, and a tool that reads the window next (Peekaboo checks its bounds before and after its
/// read) finds it still changing (2026-12-23, cmux#87856: 4 of 10 clicks refused). cmux's own animated moves
/// (``WindowZoom``, placement) keep their animation.
open class AssistiveFrameWindow: NSWindow {
    /// Sizes and places an assistive app sets now being applied.
    private var assistiveFrameSets = 0

    nonisolated open override func accessibilitySetValue(_ value: Any?, forAttribute attribute: NSAccessibility.Attribute) {
        guard attribute == .size || attribute == .position, Thread.isMainThread else {
            return super.accessibilitySetValue(value, forAttribute: attribute)
        }
        MainActor.assumeIsolated { assistiveFrameSets += 1 } // main-proof: checked Thread.isMainThread above
        defer { MainActor.assumeIsolated { assistiveFrameSets -= 1 } } // main-proof: checked Thread.isMainThread above
        super.accessibilitySetValue(value, forAttribute: attribute)
    }

    /// No frame animation while an assistive app's set is applied: the animator then sets the frame directly.
    open override func animation(forKey key: NSAnimatablePropertyKey) -> Any? {
        if key == "frame", assistiveFrameSets > 0 { return nil }
        return super.animation(forKey: key)
    }
}
