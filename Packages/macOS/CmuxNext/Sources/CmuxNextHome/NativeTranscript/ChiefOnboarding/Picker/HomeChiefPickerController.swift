import AppKit
import CmuxNextDesign

/// The model picker's window: a floating panel over the cmux window, so the chat's scroll view never clips it and
/// opening or closing it moves nothing in the chat (the chat's layout never hears of it). It takes the keys only
/// while cmux is active (``ActiveAppKeyPanel``); a click anywhere else, or Esc, closes it.
///
/// Its surface is the app's one popup glass (`Glass.makeMenuPanel`: Liquid Glass on macOS 26, the material before
/// it, opaque under Reduce Transparency), as every cmux popover's is.
final class HomeChiefPickerPanel: ActiveAppKeyPanel {
    /// The panel lost the keys (the event that took them, if a click did) or Esc was pressed.
    var onDismiss: ((NSEvent?) -> Void)?
    /// A key equivalent the panel saw first (the DEV bar's Control-Option-1 to 4); true when it was taken.
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    let fade = PopupFade()

    /// - Parameters:
    ///   - content: The layout, set edge to edge on the glass.
    ///   - size: The card's size.
    ///   - cornerRadius: The card's corner radius (the layout's shapes are concentric with it).
    init(content: NSView, size: NSSize, cornerRadius: CGFloat) {
        super.init(contentRect: PopupStyle.standard.windowFrame(forCard: NSRect(origin: .zero, size: size)),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        let card = Glass.makeMenuPanel(content: content, cornerRadius: cornerRadius)
        card.translatesAutoresizingMaskIntoConstraints = true
        card.frame = NSRect(origin: .zero, size: size)
        let host = adoptPopupStyle(card: card)
        host.cornerRadius = cornerRadius
        onKeyElsewhere = { [weak self] in self?.onDismiss?(nil) }
    }

    override func resignKey() {
        super.resignKey()
        onDismiss?(NSApp.currentEvent)
    }

    override func cancelOperation(_ sender: Any?) { onDismiss?(nil) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        onKeyEquivalent?(event) == true || super.performKeyEquivalent(with: event)
    }
}

/// Opens and closes the Chief's model picker: builds the layout the style names, sets it on glass in a
/// ``HomeChiefPickerPanel`` centred under its anchor's rectangle on screen, keeps it current while it is open, and
/// closes it. There is one picker for a Chief chat, and one place it opens: under the header's name pill
/// ("Chief >"). The pill in Chief's own messages (``HomeChiefModelPill``) opens that same panel there, so the person
/// learns where the model is changed, and nothing in the chat moves.
///
/// Motion (Lawrence 2026-12-08: smooth, never an abrupt pop). The way in: the card fades in and grows its last
/// few points out of the pill on the panel spring (`MotionSpring.panel`, a sixth of a second, no bounce). The way
/// out: it fades and draws back toward the pill on the popup's closing spring, a little faster. Both run on the
/// card's layer (transform and opacity only), so a close during the way in, or a reopen during the way out, starts
/// from what is on screen: the old panel finishes leaving under the new one. With Reduce Motion the card only
/// fades; with animation off it shows and leaves at once.
///
/// The glass is the panel's (``HomeChiefPickerPanel``): the app's popup glass in the chat's theme. Under Reduce
/// Transparency, and on a DEV stage that fixes the look whatever the theme (`solid`), the layout paints its own
/// opaque card over it (``HomeChiefPickerContentView/refresh()``), so text keeps its contrast.
final class HomeChiefPickerController {
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    var onKeyEquivalent: (NSEvent) -> Bool = { _ in false }
    private var panel: HomeChiefPickerPanel?
    private var content: HomeChiefPickerContentView?
    private weak var anchor: NSView?
    /// The press that closed the picker by taking the keys: the same press, released on the pill, must not open it.
    private var closingPress: Int?
    /// Whether the panel opened under the pill (true), or above it for lack of room.
    private var hangs = true

    static let gap: CGFloat = 6
    /// The card's size at the start of its way in, and at the end of its way out, about the edge at the pill.
    private static let openScale: CGFloat = 0.96
    private static let closeScale: CGFloat = 0.98

    /// A panel on its way out is no longer the picker: ``close()`` lets go of it.
    var isOpen: Bool { panel?.isVisible ?? false }
    /// The layout that is open, nil when closed.
    private(set) var style: HomeChiefPickerStyle?

    /// Opens the picker under `anchor` (the header's name pill), or closes it when it is open.
    func toggle(from anchor: NSView, style: HomeChiefPickerStyle, context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk,
                solid: Bool = false) {
        if isOpen { return close() }
        // The press that just closed it (a click on either pill took the keys from the panel) does not open it
        // again, whether the pill acts on the press or on its release.
        if let closingPress, let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp,
           event.eventNumber == closingPress { return }
        open(from: anchor, style: style, context: context, ink: ink, solid: solid)
    }

    /// - Parameter solid: The layout paints its opaque card (a DEV stage fixed to light or dark over any theme).
    func open(from anchor: NSView, style: HomeChiefPickerStyle, context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk,
              solid: Bool = false) {
        guard let parent = anchor.window else { return }
        close()
        let content = Self.make(style, context: context, ink: ink)
        content.isSolid = solid
        content.onAction = { [weak self] action in self?.onAction(action) }
        content.onClose = { [weak self] in self?.close() }
        content.onResize = { [weak self] animated in self?.resize(animated: animated) }
        content.refresh()
        let size = content.preferredSize
        let panel = HomeChiefPickerPanel(content: content, size: size, cornerRadius: content.cornerRadius)
        panel.appearance = NSAppearance(named: ink.isDark ? .darkAqua : .aqua)
        panel.onDismiss = { [weak self, weak panel] event in
            guard let self, let panel, panel === self.panel else { return }
            if let event, event.type == .leftMouseDown { closingPress = event.eventNumber }
            close()
        }
        panel.onKeyEquivalent = { [weak self] event in self?.onKeyEquivalent(event) ?? false }
        self.panel = panel
        self.content = content
        self.anchor = anchor
        self.style = style
        closingPress = nil
        let pill = Self.screenRect(of: anchor)
        panel.setFrame(PopupStyle.standard.windowFrame(forCard: cardFrame(size: size, pill: pill, screen: parent.screen, fresh: true)), display: false)
        panel.fade.open(panel, over: parent, toward: pill)
        animateIn(panel, toward: pill)
        let route = FocusRoute(.person, "Chief: the name pill opened the model picker")
        route.makeKey(panel)
        if let responder = content.initialResponder { _ = route.moveKeyboard(in: panel, to: responder) }
    }

    func close() {
        guard let panel else { return }
        let pill = anchor.map(Self.screenRect(of:)) ?? panel.frame
        // The panel is let go before the keys go back: the window that takes them tells the panel it lost them, and
        // that is not a second close.
        self.panel = nil
        content = nil
        style = nil
        panel.onDismiss = nil
        // Keys and clicks go back to the window under it now, not when the way out ends.
        panel.ignoresMouseEvents = true
        let route = FocusRoute(.person, "Chief: the model picker closed")
        _ = route.moveKeyboard(in: panel, to: nil)
        if panel.isKeyWindow, let parent = panel.parent, parent.isVisible { route.makeKey(parent) }
        animateOut(panel, toward: pill)
    }

    // MARK: Motion

    /// `scale` about `pivot` (a point in the layer's own space) as a sublayer transform, which Core Animation
    /// applies about the layer's anchor point.
    private static func scaled(_ scale: CGFloat, in layer: CALayer, about pivot: CGPoint) -> CATransform3D {
        let bounds = layer.bounds
        let anchor = CGPoint(x: bounds.minX + layer.anchorPoint.x * bounds.width, y: bounds.minY + layer.anchorPoint.y * bounds.height)
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = (1 - scale) * (pivot.x - anchor.x)
        transform.m42 = (1 - scale) * (pivot.y - anchor.y)
        return transform
    }

    /// The way in, on the card's layer: it fades in and grows from ``openScale`` out of the edge at the pill. The
    /// layer already holds its final values (the house's open shows a popup at once), so an interruption leaves it
    /// whole. Reduce Motion keeps the fade and drops the growth.
    private func animateIn(_ panel: NSWindow, toward pill: NSRect) {
        guard let host = panel.contentView, let layer = host.layer, Motion.canAnimate(in: host) else { return }
        let from = Self.scaled(Self.openScale, in: layer, about: panel.popupPivot(toward: pill))
        Motion.overlays.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
        Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: CATransform3DIdentity), spring: .panel,
                            from: NSValue(caTransform3D: from))
    }

    /// The way out: the card fades and draws back to ``closeScale`` toward the pill, from what is on screen, then
    /// the panel leaves its window. The fade lasts as long as the closing spring is felt, so the two end together.
    private func animateOut(_ panel: NSWindow, toward pill: NSRect) {
        let finish: @MainActor () -> Void = { [panel] in
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.resetPopupScale()
        }
        guard let host = panel.contentView, let layer = host.layer, Motion.canAnimate(in: host) else { return finish() }
        let moves = Motion.overlays.animatesMovement(in: panel)
        let duration = moves ? Motion.overlays.duration(.popoverClose) : Motion.overlays.duration(.fadeOut)
        guard duration > 0 else { return finish() }
        let shown = Motion.presentationValue(layer, "opacity") ?? layer.opacity
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { finish() } } // main-proof: CATransaction.h: the completion block is called on the main thread
        if moves {
            let to = Self.scaled(Self.closeScale, in: layer, about: panel.popupPivot(toward: pill))
            Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: to), spring: .popoverClose)
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = shown
        fade.toValue = Float(0)
        fade.duration = duration
        fade.timingFunction = Motion.fadeCurve
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        layer.add(fade, forKey: "opacity")
        CATransaction.commit()
    }

    /// New values while it is open (a pick answered) or a new ink.
    func update(context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk, solid: Bool = false) {
        guard isOpen, let content, let panel else { return }
        panel.appearance = NSAppearance(named: ink.isDark ? .darkAqua : .aqua)
        content.isSolid = solid
        content.apply(context, ink: ink)
    }

    private static func make(_ style: HomeChiefPickerStyle, context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk) -> HomeChiefPickerContentView {
        switch style {
        case .concentric: HomeChiefPickerConcentric(context: context, ink: ink)
        case .menu: HomeChiefPickerMenu(context: context, ink: ink)
        case .split: HomeChiefPickerSplit(context: context, ink: ink)
        case .lens: HomeChiefPickerLens(context: context, ink: ink)
        }
    }

    /// The anchor's rectangle on screen, as every popover of the app reads a control's (``CmuxPopoverAnchor``).
    private static func screenRect(of view: NSView) -> NSRect {
        guard let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(CmuxPopoverAnchor.rect(in: view), to: nil))
    }

    /// The card's frame on screen for a layout `size` big: under the pill and centred on it, as a popover is, or
    /// above the pill when there is no room under it; always inside the screen's visible frame. A resize keeps the
    /// edge it opened from (`fresh` false).
    private func cardFrame(size: NSSize, pill: NSRect, screen: NSScreen?, fresh: Bool) -> NSRect {
        let visible = (screen ?? NSScreen.main)?.visibleFrame
        let x = (pill.midX - size.width / 2).rounded()
        let under = NSRect(x: x, y: pill.minY - Self.gap - size.height, width: size.width, height: size.height)
        if fresh { hangs = visible.map { under.minY >= $0.minY } ?? true }
        var frame = hangs ? under : NSRect(x: x, y: pill.maxY + Self.gap, width: size.width, height: size.height)
        guard let visible else { return frame }
        frame.origin.x = min(max(frame.minX, visible.minX + 4), max(visible.minX + 4, visible.maxX - 4 - size.width))
        frame.origin.y = min(max(frame.minY, visible.minY + 4), max(visible.minY + 4, visible.maxY - 4 - size.height))
        return frame
    }

    /// The layout's size changed (the lens opened its browser): the panel takes it, from the edge nearest the pill.
    /// The window eases out to the new frame on the motion scale's standard step; with Reduce Motion, or motion
    /// off, at once.
    private func resize(animated: Bool) {
        guard isOpen, let panel, let content, let anchor else { return }
        let frame = PopupStyle.standard.windowFrame(forCard: cardFrame(size: content.preferredSize, pill: Self.screenRect(of: anchor),
                                                                       screen: panel.screen ?? anchor.window?.screen, fresh: false))
        guard frame != panel.frame else { return }
        guard animated, Motion.canAnimate(in: content), !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return panel.setFrame(frame, display: true)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.overlays.duration(.scrim)
            // A strong ease-out: quick off the mark, soft at the end.
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().setFrame(frame, display: true)
        }
    }
}
