import AppKit
import CmuxNextDesign
import CmuxNextIcons
import os

// The marks of the space switcher (cx-5k3r): each space's icon or emoji,
// colored dots, the compact dots, and the "+".
extension ProfileBarView {
    /// The mark's opacity: the current space full, others clearly dimmer.
    static func markAlpha(active: Bool, hovered: Bool) -> CGFloat { active ? 1 : (hovered ? 0.9 : 0.7) }

    /// A dot's opacity: a colored space's dot is its swatch at full strength wherever it is (the current one has its
    /// chip), so a yellow space reads as the yellow its menu shows; an uncolored dot and an icon dim as `markAlpha` says.
    static func dotAlpha(_ profile: SidebarProfile, active: Bool, hovered: Bool) -> CGFloat {
        profile.color != nil && profile.icon == nil && profile.image == nil ? 1 : markAlpha(active: active, hovered: hovered)
    }

    /// `emphasis`: while a swipe moves the chip, how close it is to this dot (1: on it), which sets the dot's
    /// alpha between its other-space and current-space look (`PagingChip.emphasis`); nil draws the state as it is.
    func draw(profile: SidebarProfile, in rect: NSRect, active: Bool, hovered: Bool, compact: Bool, emphasis: CGFloat? = nil) {
        let alpha = emphasis.map { e in
            let other = Self.dotAlpha(profile, active: false, hovered: false)
            return other + (Self.dotAlpha(profile, active: true, hovered: false) - other) * e
        } ?? Self.dotAlpha(profile, active: active, hovered: hovered)
        let color = profileColor(profile, active: active).withAlphaComponent(alpha)
        if compact {
            // Too many spaces for full marks: a small dot in the space's color.
            let diameter = min(Metrics.roomDotDiameter - 2, rect.width - 2)
            guard diameter > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: rect.midX - diameter / 2, y: rect.midY - diameter / 2, width: diameter, height: diameter))
            return
        }
        if let image = profile.image {
            // A stored image or SVG keeps its own colors, at the symbol's size and the mark's opacity.
            let side = min(Metrics.smallIconSize + Metrics.space1, rect.height - Metrics.space2)
            guard side > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
            let dest = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
            ctx.saveGState()
            ctx.setAlpha(color.alphaComponent)
            ctx.interpolationQuality = .high
            ctx.translateBy(x: 0, y: dest.maxY + dest.minY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image.image, in: dest)
            ctx.restoreGState()
            return
        }
        if let icon = profile.icon, profile.iconIsEmoji {
            let font = NSFont.systemFont(ofSize: min(Metrics.smallIconSize + Metrics.space1, rect.height - Metrics.space2))
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let size = markCache.emojiSize(icon, font: font)
            // An emoji keeps its own colors, so its opacity is the context's.
            let context = NSGraphicsContext.current?.cgContext
            context?.saveGState()
            context?.setAlpha(color.alphaComponent)
            icon.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
            context?.restoreGState()
            return
        }
        if let icon = profile.icon,
           // One weight for every state: a selection change never resizes a mark.
           let tinted = markCache.tintedSymbol(icon, accessibilityDescription: profile.name, pointSize: Metrics.smallIconSize,
                                               weight: .regular, color: color.withAlphaComponent(1), appearance: effectiveAppearance) {
            let size = tinted.size
            tinted.draw(in: NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                   width: size.width, height: size.height), from: .zero, operation: .sourceOver,
                        fraction: color.alphaComponent)
            return
        }
        // A named space without an explicit icon stays a colored dot; its name
        // remains available from the tooltip and context menu.
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let diameter = Metrics.roomDotDiameter
        ctx.setFillColor(color.cgColor)
        ctx.fillEllipse(in: CGRect(x: rect.midX - diameter / 2, y: rect.midY - diameter / 2, width: diameter, height: diameter))
    }

    /// The space's color as the Color menu's swatch draws it (Leo 2026-11-11: "this colour selection for spaces is wack"):
    /// the chosen color itself, never mixed toward the strip, so a yellow space's dot is the yellow swatch; the other
    /// spaces' colored dots are full strength too (`dotAlpha`). A space with no color draws in the label ink.
    // theme-scoped: called only from drawMarks(), inside performWithTheme
    func profileColor(_ profile: SidebarProfile, active: Bool) -> NSColor { profile.color?.markColor ?? Palette.textPrimary }

    // theme-scoped: called only from drawMarks() inside performWithTheme
    /// The New Space +: the window's standard + (``PlusButtonLook``), its glyph, weight and ink, secondary at rest
    /// and primary under the pointer, as the tab bar's New Tab + (Lawrence 2026-11-15: one + everywhere).
    func drawPlus(in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        PlusButtonLook.drawGlyph(in: context, center: CGPoint(x: rect.midX, y: rect.midY),
                                 ink: PlusButtonLook.glyphInk(hovering: hovered == Self.plusIndex, pressed: false))
    }
}

/// One pressable dot for VoiceOver.
nonisolated final class ProfileDotElement: NSAccessibilityElement {
    private let onPress: @MainActor @Sendable () -> Bool

    init(label: String, frame: NSRect, parent: Any, onPress: @escaping @MainActor @Sendable () -> Bool) {
        self.onPress = onPress
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityParent(parent)
        setAccessibilityFrameInParentSpace(frame)
    }

    /// Faults from a press that arrives off the main thread.
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.accessibility")

    /// AXEnabled: CuaDriver (0.32.0) indexes an NSAccessibilityElement, so a client can press it, only when it
    /// answers AXEnabled, though AppKit lists its AXPress either way (goal agent-shortcut-found, repro on
    /// a fleet Mac 2026-11-26: the same link with this override indexed, without it not).
    override func isAccessibilityEnabled() -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        // AppKit calls accessibility actions on the main thread; anywhere else, refuse.
        guard Thread.isMainThread else {
            Self.logger.fault("profile dot press off the main thread; refused")
            return false
        }
        let onPress = onPress
        return MainActor.assumeIsolated { onPress() } // main-proof: guarded by Thread.isMainThread above
    }
}

/// A non-interactive layer of the bar that draws through `onDraw`.
final class ProfileBarLayerView: NSView {
    var onDraw: ((NSRect) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { onDraw?(dirtyRect) }
}

extension NSImage {
    /// A copy drawn in `color` (symbol images are templates).
    func tinted(_ color: NSColor) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }
}
