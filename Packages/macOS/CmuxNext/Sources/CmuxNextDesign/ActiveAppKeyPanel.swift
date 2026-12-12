public import AppKit

/// The one rule for app panels that take the keyboard (the palette, the tab
/// group editor, the Page Info bubble).
///
/// These panels are nonactivating. A nonactivating panel that becomes key
/// takes the system keyboard even while its app is not active, so a panel
/// opened by a CLI request or in a `CMUX_NEXT_NO_ACTIVATE=1` run captured
/// what the user typed into their frontmost app. This panel takes the keys
/// only while the app is active: ``canBecomeKey`` says no otherwise, and
/// `makeKey`/`makeKeyAndOrderFront` only order it front. Shown without the
/// keys, it calls ``onKeyElsewhere`` once another window of the app becomes
/// key (a click or Cmd-Tab into the app), so the owner closes it the way a
/// click outside closes a key panel.
open class ActiveAppKeyPanel: NSPanel, PointerPassThroughWindow {
    /// Whether the app is active (tests inject their own per panel).
    public var isAppActive: () -> Bool = { NSApp?.isActive ?? false }

    /// Another window of the app took the keys while this panel was shown
    /// without them.
    public var onKeyElsewhere: (() -> Void)?
    private var keyElsewhereObserver: (any NSObjectProtocol)?
    private let shadowBandForwarder = PopupShadowBandForwarder()

    /// The panel goes away while the app is inactive, as `hidesOnDeactivate` does, except in a
    /// `CMUX_NEXT_NO_ACTIVATE=1` run: that app is never active, so a hiding panel never reached the
    /// screen there and a frame strip of the palette saw nothing change (cmux#67976). Use this, not
    /// `hidesOnDeactivate`; `debug.app_activation` hides and shows these panels as a real Cmd-Tab does.
    public var hidesWithApp = false {
        didSet { hidesOnDeactivate = hidesWithApp && !WindowPlacement.noActivate }
    }

    override open var canBecomeKey: Bool { isAppActive() }

    /// A popup window carrying a transparent shadow band (``PopupHostView``) has already placed its
    /// card inside the visible screen; let the clear band overhang screen edges so AppKit does not
    /// push the card off its anchor.
    override open func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        contentView is PopupHostView ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    override open func sendEvent(_ event: NSEvent) {
        if contentView is PopupHostView, shadowBandForwarder.forwardIfInShadowBand(event, from: self) { return }
        super.sendEvent(event)
    }

    /// Passes pointer hover through the transparent shadow band around a ``PopupHostView`` card so
    /// controls beneath it still report hover (`PointerHover.isTopmost`).
    public func passesPointer(atScreen point: CGPoint) -> Bool {
        contentView is PopupHostView && !popupCardFrame.contains(point)
    }

    override open func makeKey() {
        guard canBecomeKey else { return watchKeyElsewhere() }
        super.makeKey()
    }

    override open func makeKeyAndOrderFront(_ sender: Any?) {
        guard canBecomeKey else {
            orderFront(sender)
            return watchKeyElsewhere()
        }
        super.makeKeyAndOrderFront(sender)
    }

    override open func becomeKey() {
        super.becomeKey()
        stopWatching()
    }

    override open func orderOut(_ sender: Any?) {
        stopWatching()
        super.orderOut(sender)
    }

    private func watchKeyElsewhere() {
        guard keyElsewhereObserver == nil else { return }
        keyElsewhereObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                                                      queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { // main-proof: observer on queue: .main
                guard let self, let window, window !== self, !self.isKeyWindow else { return }
                self.stopWatching()
                // Owners ignore it once the panel is closed.
                self.onKeyElsewhere?()
            }
        }
    }

    private func stopWatching() {
        keyElsewhereObserver.map(NotificationCenter.default.removeObserver)
        keyElsewhereObserver = nil
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            stopWatching()
        }
    }
}

public extension NSApplication {
    /// The visible panels a deactivation hides: `hidesOnDeactivate` ones and every `ActiveAppKeyPanel` with
    /// `hidesWithApp` (in a no-activate run those keep `hidesOnDeactivate` off, cmux#67976). `debug.app_activation`
    /// orders these out and back as a real Cmd-Tab away and back does.
    var visiblePanelsThatHideWithTheApp: [NSWindow] {
        windows.filter {
            $0.isVisible && (($0 as? NSPanel)?.hidesOnDeactivate == true || ($0 as? ActiveAppKeyPanel)?.hidesWithApp == true)
        }
    }
}
