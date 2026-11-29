import AppKit
import CmuxNextDesignTokens

/// The key that presses a dialog button, on a small rounded plate at the button's trailing end ("Not Now esc",
/// "Turn On ↩"; Lawrence 2026-11-09): the Linear-style hint (``CmuxDialogKeycapStyle/linearKbd``, Lawrence
/// 2026-11-16), centred on the button's height one inset from its end, its corners following the button's: its radius
/// is the button's less that inset (concentric). The Keycap Playground draws the other styles to compare. It takes no clicks: the button
/// under it does.
@MainActor
final class CmuxDialogKeycapView: NSView {
    let label: ChromeLabel
    let style: CmuxDialogKeycapStyle
    /// The plate's corner when its owner sets it (a tooltip's, concentric with the tooltip); nil: the style's, concentric
    /// with the dialog button.
    let cornerOverride: CGFloat?
    /// The style's look and plate corner, asked again only when the text size, the button corner or the plate's size
    /// changes (layout runs on every resize).
    private var cachedLook: (scale: CGFloat, buttonCorner: CGFloat, look: CmuxDialogKeycapLook)?
    private var cachedCorner: (size: NSSize, scale: CGFloat, buttonCorner: CGFloat, radius: CGFloat)?

    init(_ glyph: String, style: CmuxDialogKeycapStyle = .linearKbd, cornerRadius: CGFloat? = nil) { // concentric-allow: the owner passes its own nested corner (a tooltip's radius less the keycap inset)
        label = ChromeLabel(labelWithString: glyph)
        self.style = style
        cornerOverride = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        label.font = Typography.system(.default, size: look.glyphSize, weight: look.weight)
        label.alignment = .center
        addSubview(label)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    /// The key's width for `height`: on a plate, the glyph and a little room each side, never narrower than square;
    /// a bare glyph, its own width.
    func width(forHeight height: CGFloat) -> CGFloat {
        let look = look
        guard look.hasPlate else { return ceil(label.naturalSize.width) }
        return max(height, ceil(label.naturalSize.width) + look.platePadding * 2)
    }

    /// The key's height in a button `buttonHeight` tall.
    func height(inButton buttonHeight: CGFloat) -> CGFloat {
        let look = look
        guard look.hasPlate else { return ceil(label.naturalSize.height) }
        return look.plateHeight ?? max(0, buttonHeight - look.trailing * 2)
    }

    /// Colors the plate (the title's ink, faint) and the glyph (the key hint's ink).
    func paint(ink: NSColor, glyph: NSColor) {
        let look = look
        layer?.backgroundColor = look.fillAlpha > 0 ? ink.withAlphaComponent(look.fillAlpha).cgColor : nil
        layer?.borderWidth = look.borderAlpha > 0 ? 1 : 0
        layer?.borderColor = ink.withAlphaComponent(look.borderAlpha).cgColor
        label.textColor = glyph.withAlphaComponent(glyph.alphaComponent * look.glyphAlpha)
    }

    // The button sets the plate's frame in its own layout, after the plate's layout pass: the corner follows the
    // size here too, so it never keeps the corner of an earlier size.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layer?.cornerRadius = plateCornerRadius(fitting: newSize) // concentric-allow: the style's concentric corner, or the owner's nested one
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = plateCornerRadius(fitting: bounds.size) // concentric-allow: the style's concentric corner, or the owner's nested one
        let size = label.naturalSize
        label.frame = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                             width: size.width, height: size.height)
    }

    /// The plate's corner at `size`: the owner's or the style's, at most half the plate's height; 0 with no plate.
    private func plateCornerRadius(fitting size: NSSize) -> CGFloat {
        guard look.hasPlate else { return 0 }
        guard let cornerOverride else { return styleCornerRadius(fitting: size) }
        return max(0, min(cornerOverride, min(size.width, size.height) / 2))
    }

    /// The style's look at the person's text size and the button corner now.
    var look: CmuxDialogKeycapLook {
        let scale = Typography.userScale, buttonCorner = CmuxDialogMetrics.keycapButtonCornerRadius
        if let cachedLook, cachedLook.scale == scale, cachedLook.buttonCorner == buttonCorner { return cachedLook.look }
        let look = style.look
        cachedLook = (scale, buttonCorner, look)
        return look
    }

    private func styleCornerRadius(fitting size: NSSize) -> CGFloat {
        let scale = Typography.userScale, buttonCorner = CmuxDialogMetrics.keycapButtonCornerRadius
        if let cachedCorner, cachedCorner.size == size, cachedCorner.scale == scale, cachedCorner.buttonCorner == buttonCorner {
            return cachedCorner.radius
        }
        let radius = style.keycapCornerRadius(fitting: size)
        cachedCorner = (size, scale, buttonCorner, radius)
        return radius
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
