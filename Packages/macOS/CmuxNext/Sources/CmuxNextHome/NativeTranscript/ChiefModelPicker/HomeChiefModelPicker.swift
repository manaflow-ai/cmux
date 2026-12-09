import AppKit
import CmuxNextDesign

/// Chief's one model picker: the top "Chief >" pill and Meet Chief's inline pill both open it, always anchored under
/// "Chief >", so people learn where the model changes. A real floating panel (a ``NativePopupPanel`` child window of
/// the chat's window, under a ``NativePopupHost``): the transcript never clips it, never scrolls for it and never
/// moves when it opens or closes. Its card is the app's menu glass (``Glass/makeMenuPanel(content:cornerRadius:interactive:)``):
/// Liquid Glass on macOS 26, the blur before it, the opaque surface under Reduce Transparency.
///
/// The host closes it on a click outside (the message box and the chat's background too), Escape, the app going
/// inactive, the window moving or resizing, and the panel losing the keys. It takes the keys when it opens, so the
/// search accepts typing at once. A click on a pill that opens it closes it (the pills toggle). Control-Option-1 to
/// 4 switch between the four designs while it shows.
@MainActor
final class HomeChiefModelPicker {
    private let panel = NativePopupPanel(identifier: "cmux.chief-model-picker")
    private let host: NativePopupHost
    private var content: ChiefPickerContentView?
    private weak var anchor: NSView?
    /// The views whose clicks toggle the picker themselves (the pills): not a click outside.
    private var toggles: [NSView] = []
    private var keyMonitor: Any?
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    /// The picker closed, by any rule.
    var onClose: () -> Void = {}
    /// DEV builds: Control-Option-1 to 4 while it shows: the design picked.
    var onVariant: (ChiefPickerVariant) -> Void = { _ in }

    init() {
        host = NativePopupHost(panel: panel)
        host.onDismiss = { [weak self] in self?.closed() }
        host.keepsOpen = { [weak self] event in
            guard let self, let window = event.window else { return false }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            return toggles.contains { view in
                guard let viewWindow = view.window, !view.isHiddenOrHasHiddenAncestor else { return false }
                return viewWindow.convertToScreen(view.convert(view.bounds, to: nil)).contains(point)
            }
        }
    }

    var isShown: Bool { host.isShown }

    /// The picker's window.
    var panelWindow: NSWindow { panel }

    /// Opens `variant` under `anchor` showing `snapshot`, in `appearance` (nil: the window's); clicks on `toggles`
    /// are theirs (they toggle it).
    func show(_ variant: ChiefPickerVariant, from anchor: NSView, toggles: [NSView], snapshot: ChiefPickerSnapshot, appearance: NSAppearance?) {
        guard let window = anchor.window else { return }
        let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let pill = anchor
        self.anchor = anchor
        self.toggles = toggles
        pill.themeScope.fullStrength.adopt(panel)
        panel.appearance = appearance ?? window.effectiveAppearance
        let view = ChiefPickerContentView(variant: variant)
        view.onAction = { [weak self] action in self?.onAction(action) }
        view.onClose = { [weak self] in self?.close() }
        let surface = Glass.makeMenuPanel(content: view, cornerRadius: variant.cornerRadius)
        panel.adoptPopupStyle(card: surface).cornerRadius = variant.cornerRadius
        panel.setAccessibilityLabel(HomeChiefOnboardingStrings.models)
        content = view
        view.show(snapshot)
        // A reopen during the close starts from where the fade is, so it never flashes.
        let fadeFrom = panel.isVisible ? panel.contentView?.layer?.presentation()?.opacity ?? 0 : 0
        guard host.show(size: variant.size, anchor: anchorRect, in: window, preferred: .below, makeKey: true) != nil else {
            content = nil
            return
        }
        surface.layoutSubtreeIfNeeded()
        view.frame = surface.contentView.bounds
        view.needsLayout = true
        view.focusSearch()
        watchKeys()
        animateOpen(from: fadeFrom)
    }

    /// DEV builds: Control-Option-1 to 4 while it shows (the panel has the keys; the chat's window too, for a click back there).
    private func watchKeys() {
        guard keyMonitor == nil, HomeChiefOnboardingDevBar.isAvailable else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, isShown, event.window === panel || event.window === anchor?.window,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option],
                  let digit = event.charactersIgnoringModifiers.flatMap(Int.init), let variant = ChiefPickerVariant(rawValue: digit) else {
                return event
            }
            onVariant(variant)
            return nil
        }
    }

    /// The open: the card fades in and grows from 0.96 about its centre in 160 ms on a fast ease-out (the system
    /// popover's feel), on its own layer, so the transcript under it never moves. Reduce Motion: the fade only;
    /// animation off: at once. The host's close (a fade) and a reopen during it take over from where it is.
    private func animateOpen(from opacity: Float) {
        guard let content = panel.contentView, let layer = content.layer, Motion.canAnimate(in: content) else { return }
        let duration: CFTimeInterval = 0.16
        let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = NSNumber(value: opacity)
        fade.toValue = NSNumber(value: Float(1))
        fade.duration = duration
        fade.timingFunction = timing
        layer.add(fade, forKey: "chiefPickerOpenFade")
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let bounds = layer.bounds
        // The pivot (the card's centre) from the layer's anchor, where a transform applies.
        let dx = bounds.midX - layer.anchorPoint.x * bounds.width, dy = bounds.midY - layer.anchorPoint.y * bounds.height
        let small = CATransform3DConcat(CATransform3DConcat(CATransform3DMakeTranslation(-dx, -dy, 0), CATransform3DMakeScale(0.96, 0.96, 1)),
                                        CATransform3DMakeTranslation(dx, dy, 0))
        let grow = CABasicAnimation(keyPath: "sublayerTransform")
        grow.fromValue = NSValue(caTransform3D: small)
        grow.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        grow.duration = duration
        grow.timingFunction = timing
        layer.add(grow, forKey: "chiefPickerOpenGrow")
    }

    /// Shows the engine's new answer (a pick, the check) in the open picker.
    func update(_ snapshot: ChiefPickerSnapshot) {
        guard isShown else { return }
        content?.show(snapshot)
    }

    /// Re-themes the open picker (the DEV stage).
    func setAppearance(_ appearance: NSAppearance?) {
        guard isShown else { return }
        panel.appearance = appearance ?? anchor?.window?.effectiveAppearance
    }

    func close() {
        guard isShown else { return }
        host.hide()
        closed()
    }

    private func closed() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        content = nil
        onClose()
    }
}
