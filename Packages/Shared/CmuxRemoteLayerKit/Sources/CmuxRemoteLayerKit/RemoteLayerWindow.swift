import AppKit
import os

/// Whether cmux's window holding the pane is key in the active cmux (``RemoteLayerApplication/isActive``), and whether
/// the pane has cmux's keyboard (``RemoteLayerWindow/isKeyWindow``). Set from the main thread only; read by AppKit there.
let remoteLayerHostState = OSAllocatedUnfairLock(initialState: (active: false, focused: false))

/// The helper's application. It is never the active app (it runs as an accessory and never takes focus from the
/// person), but cmux is, so it reports cmux's activation: AppKit then gives a view a click without
/// `acceptsFirstMouse`, draws selections and controls active, and blinks the caret, as in a window of cmux.
/// ``RemoteLayerHelper/run()`` makes it the shared application when the helper has none yet.
public final class RemoteLayerApplication: NSApplication {
    public override var isActive: Bool { remoteLayerHostState.withLock { $0.active } }
}

/// The window a helper's view lives in. It is never seen: its alpha is 0 and it takes no clicks, and it sits over the
/// pane on cmux's screen only so it draws at that screen's scale. cmux shows its Core Animation context instead.
/// It reports itself key while the pane has cmux's keyboard, so focus rings and carets draw.
final class RemoteLayerWindow: NSWindow {
    override var isKeyWindow: Bool { remoteLayerHostState.withLock { $0.focused && $0.active } }
    override var isMainWindow: Bool { remoteLayerHostState.withLock { $0.active } }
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
    /// a layer tree. Read through the runtime: `-[CALayer context]` and `-[CAContext contextId]` are QuartzCore's
    /// private API, the same pair Chromium and cmux's own browser hosting use (PROTOCOL.md, "The context").
    var contextID: UInt32 {
        guard var layer = contentView?.layer else { return 0 }
        while let parent = layer.superlayer { layer = parent }
        // crash-allow: `responds(to:)` is checked first; a missing SPI or key reads as no context (0), never a trap
        let selector = NSSelectorFromString("context")
        // crash-allow: checked with `responds(to:)` before the key is read
        let idSelector = NSSelectorFromString("contextId")
        guard layer.responds(to: selector), let context = layer.perform(selector)?.takeUnretainedValue() as? NSObject,
              context.responds(to: idSelector) else { return 0 }
        // crash-allow: the key was checked just above (`responds(to:)`), and the result is cast with `as?`
        guard let id = context.value(forKey: "contextId") as? NSNumber else { return 0 }
        return id.uint32Value
    }

    /// A window point from a pane point (points from the pane's top left).
    func windowPoint(x: Double, y: Double) -> NSPoint {
        NSPoint(x: x, y: (contentView?.bounds.height ?? frame.height) - y)
    }
}
