public import AppKit

/// Theme hooks supplied by the composition root so `CmuxNextHostPressureUI` does not depend on `CmuxNextDesign`.
@MainActor
public struct HostPressureGaugeTheme {
    public enum Ink { case primary, secondary, tertiary }
    public var space1: CGFloat
    public var space2: CGFloat
    public var captionFont: NSFont
    public var captionDigitsFont: NSFont
    public var makeLabel: @MainActor (String, NSFont, Ink, NSTextAlignment, (() -> NSColor)?) -> NSView
    public var barColors: @MainActor (NSView, String) -> (track: CGColor, fill: CGColor)
    public var chipFill: @MainActor (NSView) -> CGColor
    public var levelColor: @MainActor (String) -> NSColor
    public var setToolTip: @MainActor (NSView, String?) -> Void

    public init(space1: CGFloat = 4, space2: CGFloat = 8,
                captionFont: NSFont = .systemFont(ofSize: NSFont.smallSystemFontSize),
                captionDigitsFont: NSFont = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                makeLabel: @escaping @MainActor (String, NSFont, Ink, NSTextAlignment, (() -> NSColor)?) -> NSView = Self.defaultLabel,
                barColors: @escaping @MainActor (NSView, String) -> (track: CGColor, fill: CGColor) = Self.defaultBarColors,
                chipFill: @escaping @MainActor (NSView) -> CGColor = { _ in NSColor.quaternaryLabelColor.cgColor },
                levelColor: @escaping @MainActor (String) -> NSColor = Self.defaultLevelColor,
                setToolTip: @escaping @MainActor (NSView, String?) -> Void = { $0.toolTip = $1 }) {
        self.space1 = space1; self.space2 = space2; self.captionFont = captionFont; self.captionDigitsFont = captionDigitsFont
        self.makeLabel = makeLabel; self.barColors = barColors; self.chipFill = chipFill; self.levelColor = levelColor; self.setToolTip = setToolTip
    }

    public static let `default` = HostPressureGaugeTheme()

    public static func defaultLevelColor(_ level: String) -> NSColor {
        switch level { case "critical": .systemRed; case "warn": .systemOrange; default: .systemGreen }
    }

    public static func defaultBarColors(_ view: NSView, _ level: String) -> (track: CGColor, fill: CGColor) {
        (NSColor.quaternaryLabelColor.cgColor, defaultLevelColor(level).cgColor)
    }

    public static func defaultLabel(_ text: String, _ font: NSFont, _ ink: Ink, _ alignment: NSTextAlignment, _ color: (() -> NSColor)?) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.alignment = alignment
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.textColor = color?() ?? { switch ink { case .primary: .labelColor; case .secondary: .secondaryLabelColor; case .tertiary: .tertiaryLabelColor } }()
        return label
    }
}
