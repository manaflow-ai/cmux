import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import QuartzCore

/// Unified floating Liquid Glass 3-column Chief model picker (`NSPanel`) opened by BOTH the top
/// `Chief >` header pill AND the inline Meet Chief onboarding pill, always anchored cleanly beneath
/// the top `Chief >` header pill:
/// - 0 px layout shift in the transcript.
/// - Single native macOS 26 `NSGlassEffectView` surface via `Glass.makeMenuPanel` (`ThemedHostingView`).
/// - Crisp `Motion.overlays` scale-and-fade open/close animation anchored toward `Chief >` (respects Reduce Motion).
/// - Dismisses on click outside (including clicking the message composer), `Esc`, window move/resize, or toggle.
@MainActor
final class HomeChiefModelPickerPanel {
    private let model: HomeChiefOnboardingViewModel
    private let popup = NativePopupHost(panel: NativePopupPanel(identifier: "cmux.home.chiefModelPicker"))
    private let card: OverlaySurfaceView
    private weak var anchor: NSView?

    var onClose: (_ returnFocus: Bool) -> Void = { _ in }

    init(model: HomeChiefOnboardingViewModel) {
        self.model = model
        let content = makeChiefModelPickerHostingView(model: model)
        content.translatesAutoresizingMaskIntoConstraints = false
        content.setAccessibilityIdentifier("cmux.home.chiefModelPicker")
        card = Glass.makeMenuPanel(content: content, cornerRadius: 16)
        popup.panel.adoptPopupStyle(card: card)
        popup.onDismiss = { [weak self] in
            guard let self else { return }
            let returnFocus = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.keyCode == 53
            self.model.didCloseFloatingPicker()
            self.onClose(returnFocus)
        }
    }

    var isShown: Bool { popup.isShown }

    @discardableResult
    func show(relativeTo anchor: NSView, toggles: [NSView], extraKeepOpen: @escaping (NSEvent) -> Bool = { _ in false }) -> Bool {
        guard let window = anchor.window, window.isVisible else { return false }
        self.anchor = anchor
        model.prepareForOpen()
        model.isFloatingPickerOpen = true

        popup.panel.adoptThemeScope(of: anchor)
        card.applyTheme()

        let weakToggles = toggles.map { WeakToggleView(view: $0) }
        popup.keepsOpen = { event in
            if extraKeepOpen(event) { return true }
            return weakToggles.contains { entry in
                guard let view = entry.view, !view.isHiddenOrHasHiddenAncestor, event.window === view.window else { return false }
                return view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            }
        }

        let anchorRect = window.convertToScreen(anchor.convert(CmuxPopoverAnchor.rect(in: anchor), to: nil))
        let maxWidth = max(360, window.frame.width - 24)
        let size = CGSize(width: min(HomeChiefModelPickerView.panelWidth, maxWidth),
                          height: HomeChiefModelPickerView.panelHeight)

        let wasShown = popup.isShown
        guard popup.show(size: size, anchor: anchorRect, in: window, preferred: .below, centered: true, makeKey: true) != nil else {
            model.didCloseFloatingPicker()
            return false
        }

        if !wasShown {
            animateOpen(toward: anchorRect)
        }
        return true
    }

    func close(returnFocus: Bool = false) {
        guard popup.isShown || model.isFloatingPickerOpen else { return }
        if let content = popup.panel.contentView, let layer = content.layer,
           Motion.overlays.animatesMovement, Motion.overlays.canAnimate(in: content) {
            let pivot = popup.panel.popupPivot(toward: popup.anchor)
            let shrink = Motion.scale(Motion.panelCloseScale, about: pivot, in: layer)
            _ = Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: shrink), spring: .popoverClose)
        }
        popup.hide()
        model.didCloseFloatingPicker()
        onClose(returnFocus)
    }

    func closePanelForDeinit() {
        popup.closePanel()
        model.didCloseFloatingPicker()
    }

    private func animateOpen(toward anchorRect: CGRect) {
        guard let content = popup.panel.contentView else { return }
        content.wantsLayer = true
        guard let layer = content.layer, Motion.overlays.canAnimate(in: content) else { return }
        let pivot = popup.panel.popupPivot(toward: anchorRect)
        if Motion.overlays.animatesFades {
            _ = Motion.overlays.set(layer, "opacity", to: NSNumber(value: Float(1)), fade: .fadeIn, from: NSNumber(value: Float(0)))
        }
        if Motion.overlays.animatesMovement {
            let start = Motion.scale(Motion.panelOpenScale, about: pivot, in: layer)
            _ = Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: CATransform3DIdentity),
                                    spring: .panel, from: NSValue(caTransform3D: start))
        }
    }
}

private struct WeakToggleView {
    weak var view: NSView?
}
