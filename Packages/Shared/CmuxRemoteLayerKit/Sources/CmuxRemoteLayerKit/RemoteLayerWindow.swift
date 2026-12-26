import AppKit
import CmuxRemoteLayerWire

/// The helper's application. It is never the active app (it runs as an accessory and never takes focus from the
/// person), but cmux is, so it reports cmux's activation: AppKit then gives a view a click without
/// `acceptsFirstMouse`, draws selections and controls active, and blinks the caret, as in a window of cmux.
/// ``RemoteLayerHelper/run()`` makes it the shared application when the helper has none yet.
public final class RemoteLayerApplication: NSApplication {
    public override var isActive: Bool { windows.contains { ($0 as? RemoteLayerWindow)?.hostActive == true } }

    /// The pane window that has cmux's keyboard (else the helper's first one) is the key and main window, as the
    /// window a person types in is in an app. AppKit's own are nil, since the window never becomes key for real, and an
    /// action sent to no target starts at them: a text view's Cut, Copy and Paste menu, a button with no target,
    /// `NSApp.sendAction(_:to: nil, from:)` found nothing and stayed disabled or did nothing.
    public override var keyWindow: NSWindow? { super.keyWindow ?? paneWindow }
    public override var mainWindow: NSWindow? { super.mainWindow ?? paneWindow }

    private var paneWindow: NSWindow? {
        let panes = windows.compactMap { $0 as? RemoteLayerWindow }
        return panes.first { $0.hostFocused } ?? panes.first
    }

    /// The element with the keyboard, for an assistive app. AppKit asks a window of its own that is key, and tells a
    /// field it is focused only if this names it. With cmux in the background there is no such window, and a field the
    /// app had just focused read as not focused, where the same app in a window of its own says it is.
    public override var accessibilityFocusedUIElement: Any? {
        // main-proof: checked first
        guard Thread.isMainThread, let pane = MainActor.assumeIsolated({ focusedPane }) else { return super.accessibilityFocusedUIElement }
        return pane.accessibilityFocusedUIElement
    }

    /// The pane window with cmux's keyboard, unless a window of the helper's own (a panel) is key.
    private var focusedPane: NSWindow? {
        super.keyWindow == nil ? windows.first { ($0 as? RemoteLayerWindow)?.hostFocused == true } : nil
    }

    /// Makes `app` the SDK's application when something made a plain `NSApplication` before the helper: an
    /// `NSHostingView` or a window made before ``RemoteLayerHelper/init(name:view:)`` makes one, and the helper then
    /// drew as an inactive app (gray selections, no caret blink, first clicks only activating) with nothing sent to no
    /// target reaching it. It becomes an instance of this class, which adds no storage. False for an app's own
    /// subclass, which stays as it is.
    @discardableResult
    static func adopt(_ app: NSApplication) -> Bool {
        if app is RemoteLayerApplication { return true }
        guard object_getClass(app) == NSApplication.self else { return adoptObserved(app) }
        object_setClass(app, RemoteLayerApplication.self)
        return true
    }
}

/// AppKit's private live-resize methods on `NSWindow`, declared so ``RemoteLayerWindow/setLiveResize(_:)`` takes their
/// selectors with `#selector`. Nothing conforms: the window asks `responds(to:)` first, so without them nothing happens.
@objc protocol RemoteLayerLiveResizeMethods {
    /// `-[NSWindow _startLiveResize]`.
    @objc(_startLiveResize) func startLiveResize()
    /// `-[NSWindow _endLiveResize]`.
    @objc(_endLiveResize) func endLiveResize()
}

/// The window a helper's view lives in. It is never seen: its alpha is 0 and it takes no clicks. cmux shows its Core
/// Animation context instead. Its top left sits at the pane's on screen, so menus and the input method's candidates
/// open where the person sees the view, and the window draws at that screen's scale. It is the helper's canvas: larger
/// than the pane and the same size while the pane resizes (``RemoteLayerHelper``). It reports itself key while the
/// pane has cmux's keyboard, so focus rings and carets draw.
final class RemoteLayerWindow: NSWindow {
    /// cmux's window holding the pane is key in the active cmux (``RemoteLayerApplication/isActive`` reads it).
    var hostActive = false
    /// The pane has cmux's keyboard.
    var hostFocused = false
    /// The window server's number of cmux's window, while the helper's elements stand in it.
    var hostWindowNumber: Int?

    /// The window an assistive app is told an element here is in, by number. AppKit asks this private method of
    /// `NSWindow` for it. With this window's own, a computer-use tool that works in cmux's window took the helper's
    /// elements for another window's, and pressed a tab of cmux in place of a checkbox (Peekaboo 4.11.0, 2026-12-22).
    @objc(accessibilityWindowNumber) func numberForAssistiveApps() -> Int { hostWindowNumber ?? windowNumber }

    override var isKeyWindow: Bool { hostFocused && hostActive }
    override var isMainWindow: Bool { hostActive }
    /// Never key for real: the window server would then send it the person's keys.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// ``hideKeepingFocus(_:)`` is hiding a view.
    private var keepsFocus = false

    /// Hides `view` and leaves the focus where it is. AppKit takes it from a view inside one being hidden and never
    /// gives it back: the field ended its edit, and a person who switched tabs and came back typed into nothing.
    func hideKeepingFocus(_ view: NSView) {
        keepsFocus = true
        defer { keepsFocus = false }
        view.isHidden = true
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        keepsFocus ? false : super.makeFirstResponder(responder)
    }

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
        // The Tab order is worked out again when it is next used after views come and go, as in the window SwiftUI's
        // hosting view gets as an app's content (and Interface Builder's default). Without it AppKit works out a new
        // table row's part of the order at once, laying the row out first: an assistive app reading a list's rows
        // makes a row for each one off screen, and the helper's elements read 1.6 times slower than in the app's
        // own window (cua-driver's look 831 ms against 131 ms for cmux's copy, 2026-12-23). A helper that links its
        // key views by hand sets this back to false from its view (PROTOCOL.md, "Keyboard and text input").
        autorecalculatesKeyViewLoop = true
    }

    /// The window's Core Animation context id: the root layer of its tree is what cmux shows. 0 before the window has
    /// a layer tree (PROTOCOL.md, "The context").
    var contextID: UInt32 {
        guard let layer = contentView?.layer else { return 0 }
        return RemoteLayerCoreAnimationContext(layer: layer)?.id ?? 0
    }

    /// cmux is resizing the pane (``setLiveResize(_:)``).
    private(set) var liveResizing = false

    /// AppKit's own live resize for the window's views, as when a person drags a window's edge: every view gets
    /// `viewWillStartLiveResize`, reads `inLiveResize` true until `viewDidEndLiveResize`, and may draw cheaply in
    /// between (a table defers its columns, a view preserving its content redraws only what a resize uncovers). The
    /// window's size never changes in it; only the pane's view does. AppKit's private methods for it are asked for
    /// first; without them only ``RemoteLayerHelper/onLiveResize`` tells the view.
    func setLiveResize(_ on: Bool) {
        guard on != liveResizing else { return }
        liveResizing = on
        let selector = on ? #selector(RemoteLayerLiveResizeMethods.startLiveResize) : #selector(RemoteLayerLiveResizeMethods.endLiveResize)
        if responds(to: selector) { perform(selector) }
    }

    /// A window point from a pane point (points from the pane's top left, which is the window's).
    func windowPoint(x: Double, y: Double) -> NSPoint {
        NSPoint(x: x, y: (contentView?.bounds.height ?? frame.height) - y)
    }
}
