import AppKit

extension SidebarStyle {
    /// An archived name's ink: the tertiary step while it reads apart from the name's own ink. In a see-through window
    /// (a background image, or `background-opacity` under 1) the theme keeps its quieter inks readable over any desktop
    /// behind it (cmux-theme-tokens `inks`), so the tertiary step can come out as the title's own ink and an archived
    /// row would draw like a live one (Aziz, 2026-12-02: no dimming in NIGHTLY over a background picture). Then the
    /// name takes its own ink at ``archivedAlpha``, as the row's icon does.
    static func archivedNameInk(own: NSColor, tertiary: NSColor) -> NSColor {
        guard let a = luminance(own), let b = luminance(tertiary),
              (max(a, b) + 0.05) / (min(a, b) + 0.05) < archivedInkMinimumContrast else { return tertiary }
        return own.withAlphaComponent(own.alphaComponent * archivedAlpha)
    }
    /// The least WCAG contrast between an archived name's tertiary ink and the name's own ink at which the step alone
    /// reads as dimmed. The default themes' steps are 3:1 and more apart; a see-through window's can meet at 1:1.
    static let archivedInkMinimumContrast = 1.5
    /// `color`'s relative luminance (WCAG 2) in sRGB; nil for a color with no sRGB form (a pattern).
    private static func luminance(_ color: NSColor) -> Double? {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        func linear(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }
}
