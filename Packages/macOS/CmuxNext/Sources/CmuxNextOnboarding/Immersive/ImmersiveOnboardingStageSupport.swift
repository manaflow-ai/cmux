import AppKit

@MainActor
final class LanguageMenuHandler: NSObject {
    private let onSelect: @MainActor (String) -> Void

    init(onSelect: @escaping @MainActor (String) -> Void) {
        self.onSelect = onSelect
    }

    @objc func pick(_ sender: NSMenuItem) {
        if let code = sender.representedObject as? String {
            onSelect(code)
        }
    }
}


final class ImmersiveStageWindow: NSWindow {
    var acceptsKey: Bool
    var onResignKey: (@MainActor () -> Void)?
    /// Set by the hand-off while it runs: a stage window taking key is the person back on onboarding.
    var onBecomeKey: (@MainActor () -> Void)?

    init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool, acceptsKey: Bool) {
        self.acceptsKey = acceptsKey
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }
}

/// Plain transparent click-swallowing view placed inside `clickBlockerWindow` strictly over dimmed regions.
@MainActor
final class ClickBlockerView: NSView {
    var onBlockedClick: (@MainActor () -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { self }
    override func mouseDown(with event: NSEvent) {
        onBlockedClick?()
    }
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// Visual-only (`ignoresMouseEvents = true` window) GPU-composited spotlight mask over the real cmux window.
///
/// Dims irrelevant panes/sidebar with a smooth even-odd rounded cutout + luminous hairline rim, and
/// displays the gently bouncing `← Click webapp` indicator & pulsing row glow on Beat 4 without ever
/// interfering with real mouse clicks in the sidebar or active panes.
@MainActor
