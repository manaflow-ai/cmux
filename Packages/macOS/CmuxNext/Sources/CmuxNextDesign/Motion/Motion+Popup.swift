public import AppKit

/// Open and close of a popup window that a control opened (cx-f6i7): the
/// Chief pill's settings card, the group editors under a tab group chip or a
/// sidebar group header, page info, the toolbar menus. The card opens at its
/// final size and opacity in the same frame as the click. It closes with an
/// opacity-only fade (`fadeOut`, no scale animation). A reopen during the
/// close continues from what is on screen. `ui.animationSpeed` "off" or
/// disabled overlay animations apply the close in one frame.
///
/// Close motion runs on the content view's layer, never the window's alpha.
/// The window is opaque while the popup is up, and opening ends any stale
/// close animation before the card is shown.
@MainActor
public extension NSWindow {
    /// The point the popup closes toward, in its content view: the middle of
    /// the content edge nearest `anchor` (screen coordinates), at the
    /// anchor's horizontal center when that falls inside the popup.
    func popupPivot(toward anchor: CGRect) -> CGPoint {
        let host = contentView as? PopupHostView
        let cardBounds: CGRect? = host.flatMap { host in
            if !host.card.frame.isEmpty { return host.card.frame }
            let resting = host.restingCardRect
            return resting.width > 0 && resting.height > 0 ? resting : nil
        }
        let bounds = cardBounds
            ?? contentView?.bounds
            ?? CGRect(origin: .zero, size: frame.size)
        let x = min(max(anchor.midX - frame.minX, bounds.minX), bounds.maxX)
        // Window content is y-up: an anchor above the popup pivots on its top edge.
        let y = anchor.midY >= frame.midY ? bounds.maxY : bounds.minY
        return CGPoint(x: x, y: y)
    }

    /// Opens the popup at its final size and opacity in this frame. Popup and
    /// menu entrances never animate; their close fades out at full size.
    func openPopup(pivot: CGPoint) {
        _ = pivot // Kept at the call site for the matching close pivot.
        showPopupAtOnce()
    }

    /// Shows the popup's card at its size and full opacity in this frame, ending any open or close
    /// on screen, including a reopen during a close.
    func showPopupAtOnce() {
        if let content = contentView {
            content.wantsLayer = true
            if let layer = content.layer {
                layer.removeAnimation(forKey: "opacity")
                layer.removeAnimation(forKey: "sublayerTransform")
                setPopupLayer(layer, opacity: 1, transform: CATransform3DIdentity)
            }
        }
        alphaValue = 1
    }

    /// Fades the popup's card out at its full size (opacity only, no scale), then
    /// runs `completion` (which orders it out and calls ``resetPopupScale()``).
    func closePopup(pivot: CGPoint, completion: @escaping @MainActor () -> Void) {
        _ = pivot // Kept at the call site for source compatibility.
        guard let content = contentView, let layer = content.layer, Motion.canAnimate(in: content) else {
            alphaValue = 0
            return completion()
        }
        layer.removeAnimation(forKey: "sublayerTransform")
        guard Motion.overlays.duration(.fadeOut) > 0 else {
            layer.removeAnimation(forKey: "opacity")
            setPopupLayer(layer, opacity: 0, transform: CATransform3DIdentity)
            return completion()
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion() } } // main-proof: CATransaction.h: the completion block is called on the main thread
        setPopupLayer(layer, opacity: nil, transform: CATransform3DIdentity)
        Motion.overlays.set(layer, "opacity", to: NSNumber(value: Float(0)), fade: .fadeOut)
        CATransaction.commit()
    }

    /// Clears a finished close (the card's fade and scale) so the next open starts clean.
    func resetPopupScale() {
        guard let layer = contentView?.layer else { return }
        layer.removeAnimation(forKey: "sublayerTransform")
        layer.removeAnimation(forKey: "opacity")
        setPopupLayer(layer, opacity: 1, transform: CATransform3DIdentity)
    }

    /// Writes the card layer's model values without an implicit animation.
    private func setPopupLayer(_ layer: CALayer, opacity: Float?, transform: CATransform3D?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let opacity { layer.opacity = opacity }
        if let transform { layer.sublayerTransform = transform }
        CATransaction.commit()
    }
}

/// One popup window's open and close (`openPopup` / `closePopup`) for an
/// owner that shows and hides it: a close that ends after a reopen leaves
/// the popup up, and a close ends even when its owner is gone by then.
@MainActor
public final class PopupFade {
    /// A close is fading the popup out; it counts as closed.
    public private(set) var isClosing = false
    private var generation = 0

    public init() {}

    /// Shows `window` (already placed) over `parent`, growing out of
    /// `anchor` (screen coordinates); a reopen during the close continues
    /// from what is on screen.
    public func open(_ window: NSWindow, over parent: NSWindow, toward anchor: CGRect) {
        generation += 1
        let opening = !window.isVisible || isClosing
        isClosing = false
        window.ignoresMouseEvents = false
        if !window.isVisible { window.alphaValue = 0 }
        let reparenting = window.parent !== parent
        if reparenting { window.parent?.removeChildWindow(window) }
        let activeLookChanged = window.prepareInheritedActiveLook(for: parent)
        if reparenting { parent.addChildWindow(window, ordered: .above) }
        window.contentView?.layoutSubtreeIfNeeded()
        if opening || activeLookChanged {
            window.refreshInheritedActiveLook()
            window.contentView?.layoutSubtreeIfNeeded()
        }
        window.orderFront(nil)
        // The icon picker is a menu-like control: the instant-menu rule applies
        // even though PopupFade also services animated card panels.
        if opening { window.openPopup(pivot: window.popupPivot(toward: anchor)) }
    }

    /// Fades `window` out toward `anchor`, then takes it off its window.
    /// Keys and clicks go back to the window under it now, not when the
    /// fade ends.
    public func close(_ window: NSWindow, toward anchor: CGRect) {
        guard window.isVisible, !isClosing else { return }
        window.ignoresMouseEvents = true
        window.makeFirstResponder(nil)
        PointerHover.notifyWindowKeyOrClose(window)
        if window.isKeyWindow, let parent = window.parent, parent.isVisible { parent.makeKey() }
        generation += 1
        isClosing = true
        let closing = generation
        window.closePopup(pivot: window.popupPivot(toward: anchor)) { [self, window] in
            guard generation == closing else { return }
            isClosing = false
            window.parent?.removeChildWindow(window)
            window.orderOut(nil)
            window.resetPopupScale()
        }
    }
}
