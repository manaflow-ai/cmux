import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// cmux#87856, 2026-12-23: once an assistive app has turned on `AXEnhancedUserInterface` (cua-driver does), AppKit
/// animates a size or place set on a window for about 0.1 s while it already reports the new frame. Peekaboo, run right
/// after a resize, read the window's bounds before and after its look, found them changing and refused 4 of 10 clicks.
/// The cmux window (``AssistiveFrameWindow``) takes such a set at once; a plain window shows the animation is AppKit's.
@MainActor @Suite(.serialized, .closesItsWindows) struct AssistiveFrameWindowTests {
    private static let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    private static let content = CGRect(x: 200, y: 200, width: 600, height: 400)

    private func window(_ assistive: Bool) -> NSWindow {
        _ = NSApplication.shared
        let window = assistive
            ? AssistiveFrameWindow(contentRect: Self.content, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            : NSWindow(contentRect: Self.content, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: CGRect(origin: .zero, size: Self.content.size))
        window.orderFrontRegardless()
        return window
    }

    /// The window's frame right after an assistive app's size set and place set, with enhanced interface on.
    private func setByAssistiveApp(_ window: NSWindow) -> (size: CGSize, origin: CGPoint) {
        NSApplication.shared.accessibilitySetValue(true, forAttribute: Self.enhanced)
        defer { NSApplication.shared.accessibilitySetValue(false, forAttribute: Self.enhanced) }
        window.accessibilitySetValue(NSValue(size: CGSize(width: 540, height: 360)), forAttribute: .size)
        let size = window.frame.size
        window.accessibilitySetValue(NSValue(point: CGPoint(x: 260, y: 240)), forAttribute: .position)
        return (size, window.frame.origin)
    }

    @Test func aSizeOrPlaceAnAssistiveAppSetsIsTheWindowsAtOnce() {
        guard !NSScreen.screens.isEmpty else { return }
        let plain = window(false), fixed = window(true)
        defer { plain.close(); fixed.close() }
        let animated = setByAssistiveApp(plain)
        #expect(animated.size != CGSize(width: 540, height: 360), "AppKit no longer animates the set: \(animated)")
        let now = setByAssistiveApp(fixed)
        #expect(now.size == CGSize(width: 540, height: 360), "right after the size set: \(now.size)")
        RunLoop.current.run(until: Date().addingTimeInterval(0.4)) // an animation would still be moving the window
        #expect(fixed.frame.size == now.size && fixed.frame.origin == now.origin, "settled \(fixed.frame), right after \(now)")
        #expect(now.origin != Self.content.origin, "the place set did not move the window: \(now.origin)")
    }

    /// A drag, zoom or placement is no assistive app's set: the window keeps AppKit's frame animation for them.
    @Test func itsOwnFrameChangesKeepTheirAnimation() {
        guard !NSScreen.screens.isEmpty else { return }
        let fixed = window(true), plain = window(false)
        defer { fixed.close(); plain.close() }
        #expect(plain.animation(forKey: "frame") != nil, "AppKit no longer gives a window a frame animation")
        #expect(fixed.animation(forKey: "frame") != nil, "outside an assistive app's set the window lost its frame animation")
    }
}
