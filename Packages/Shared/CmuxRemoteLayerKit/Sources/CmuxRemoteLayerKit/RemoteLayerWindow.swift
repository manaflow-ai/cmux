import AppKit
import CmuxRemoteLayerWire

/// The helper's application. It is never the active app (it runs as an accessory and never takes focus from the
/// person), but cmux is, so it reports cmux's activation: AppKit then gives a view a click without
/// `acceptsFirstMouse`, draws selections and controls active, and blinks the caret, as in a window of cmux.
/// ``RemoteLayerHelper/run()`` makes it the shared application when the helper has none yet.
public final class RemoteLayerApplication: NSApplication {
    public override var isActive: Bool { windows.contains { ($0 as? RemoteLayerWindow)?.hostActive == true } }
}

/// The window a helper's view lives in. It is never seen: its alpha is 0 and it takes no clicks, and it sits over the
/// pane on cmux's screen only so it draws at that screen's scale. cmux shows its Core Animation context instead.
/// It reports itself key while the pane has cmux's keyboard, so focus rings and carets draw.
final class RemoteLayerWindow: NSWindow {
    /// cmux's window holding the pane is key in the active cmux (``RemoteLayerApplication/isActive`` reads it).
    var hostActive = false
    /// The pane has cmux's keyboard.
    var hostFocused = false

    override var isKeyWindow: Bool { hostFocused && hostActive }
    override var isMainWindow: Bool { hostActive }
    /// Never key for real: the window server would then send it the person's keys.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), styleMask: [.borderless],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        alphaValue = 0
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        level = .normal
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        animationBehavior = .none
    }

    /// The window's Core Animation context id: the root layer of its tree is what cmux shows. 0 before the window has
    /// a layer tree (PROTOCOL.md, "The context").
    var contextID: UInt32 {
        guard let layer = contentView?.layer else { return 0 }
        return RemoteLayerCoreAnimationContext(layer: layer)?.id ?? 0
    }

    /// A window point from a pane point (points from the pane's top left).
    func windowPoint(x: Double, y: Double) -> NSPoint {
        NSPoint(x: x, y: (contentView?.bounds.height ?? frame.height) - y)
    }
}
