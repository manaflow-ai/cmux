import AppKit
import CmuxNextDesign

/// A pinned group's bar pin: what tests read of it, and the pin as its own Unpin (Leo 2026-11-29: "i can neither unpin
/// by clicking the pin icon"): a press on the pin unpins the group instead of folding it, and under the pointer it
/// previews the unpinned bar (`SidebarPinToggle`), as a pinned workspace row's pin does.
extension GroupHeaderRowView {
    /// The pinned group's pin square in the header's coordinates; nil when it draws no pin (tests, #38061).
    var pinSquareFrame: CGRect? { pin.isHidden || pin.image == nil ? nil : pin.frame }
    /// The pin's drawn ink in the header's coordinates; nil without a pin (tests).
    var pinInkFrame: CGRect? {
        guard let square = pinSquareFrame, let image = pin.image,
              let ink = SidebarGlyphInk.shared.box(of: image, glyph: SidebarItemRowView.pinGlyph) else { return nil }
        return SidebarItemRowView.drawnInk(ink, image: image, in: square)
    }

    /// Lays the toggle over the drawn pin (`shows`: the bar draws its pin and is not renaming). Made when a pinned
    /// group first offers Unpin.
    func layoutPinToggle(shows: Bool) {
        let offers = shows && onUnpin != nil
        if offers, pinToggle == nil {
            let toggle = SidebarPinToggle(over: pin, label: GroupEditorStrings.unpin)
            toggle.onUnpin = { [weak self] in self?.onUnpin?() }
            toggle.button.tintOverride = pinButton.tintOverride
            toggle.button.hover.onStateChange = { [weak self] _ in self?.controlsLitChanged() }
            addSubview(toggle.button)
            pinToggle = toggle
        }
        let id = accessibilityIdentifier()
        pinToggle?.button.setAccessibilityIdentifier(id.isEmpty ? nil : id + ".leadingPin")
        pinToggle?.place(over: pin.frame, enabled: offers)
    }
}

extension GroupHeaderRowView {
    /// A button is lit: the pointer on it or pressing it, or the more button's editor open (`onControlsLit`).
    var controlsLit: Bool {
        let hovers = [addButton.hover, moreButton.hover, pinButton.hover] + (pinToggle.map { [$0.button.hover] } ?? [])
        return hovers.contains { $0.state.hovering || $0.state.pressed || $0.state.lit }
    }

    func controlsLitChanged() { onControlsLit?(controlsLit) }
}
