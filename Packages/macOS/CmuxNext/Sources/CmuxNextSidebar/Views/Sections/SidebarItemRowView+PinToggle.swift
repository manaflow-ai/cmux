import AppKit
import CmuxNextDesign

/// A pinned workspace row's leading pin: what tests read of it, and the pin as its own Unpin (Leo 2026-11-29: "i can
/// neither unpin by clicking the pin icon nor can i do anything with right clicking the workspace").
extension SidebarItemRowView {
    /// The pin's drawn ink in the row's coordinates; nil without a pin (tests).
    var pinInkFrame: CGRect? {
        guard !pin.isHidden, let image = pin.image, let ink = SidebarGlyphInk.shared.box(of: image, glyph: Self.pinGlyph) else { return nil }
        return Self.drawnInk(ink, image: image, in: pin.frame)
    }

    /// The pin's square in the row's coordinates; nil without a pin (tests): Home's glyph square (`SidebarStyle.pinGlyphSide`).
    var pinSquareFrame: CGRect? { pin.isHidden || pin.image == nil ? nil : pin.frame }
    /// The leading pin's view (tests: it and every view over it must be shown, #63247).
    var pinSquareView: NSView { pin }

    /// A drawn pin of a workspace the row can unpin is its own Unpin: a press on it unpins, and under the pointer it
    /// previews the unpinned state (`SidebarPinToggle`). Not in edit mode, where a press only drags.
    func layoutPinToggle(over pinFrame: CGRect, shows: Bool) {
        let offers = shows && onUnpin != nil && info.workspace != nil && !isEditing
        if offers, pinToggle == nil {
            let toggle = SidebarPinToggle(over: pin, label: Strings.unpinWorkspace)
            toggle.markRestAlpha = SidebarStyle.glyphOpacity
            toggle.onUnpin = { [weak self] in self?.onUnpin?() }
            addSubview(toggle.button)
            pinToggle = toggle
        }
        if let workspace = info.workspace {
            pinToggle?.button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(workspace.rawValue).leadingPin")
        }
        pinToggle?.place(over: pinFrame, enabled: offers)
    }
}
