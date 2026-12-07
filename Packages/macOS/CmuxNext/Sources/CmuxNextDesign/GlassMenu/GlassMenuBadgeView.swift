public import AppKit

/// A compact trailing badge drawn inside a ``GlassMenu`` row when its `NSMenuItem` carries an
/// `NSMenuItemBadge` (such as the signed-in account's subscription tier: Free, Plus, Pro, Max, Team).
///
/// Styled purely from ``Palette`` theme tokens inside `performWithTheme` and drawn as a compact
/// capsule pill (`bounds.height / 2`) matching Settings' plan badge across light, dark, and custom themes.
@MainActor
final class GlassMenuBadgeView: NSView {
    enum Tier: Equatable {
        case free
        case plus
        case pro
        case max
        case team
        case neutral

        static func from(_ text: String) -> Tier {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "free": return .free
            case "plus": return .plus
            case "pro", "founders": return .pro
            case "max": return .max
            case "team": return .team
            default: return .neutral
            }
        }
    }

    let text: String
    let tier: Tier
    private let label: ChromeLabel

    init(text: String) {
        self.text = text
        self.tier = Tier.from(text)
        self.label = ChromeLabel(labelWithString: text)
        super.init(frame: .zero)
        wantsLayer = true
        let weight: NSFont.Weight = tier == .max ? .semibold : .medium
        let fontSize = max(9.5, Typography.caption.pointSize - 1)
        label.font = Typography.system(.default, size: fontSize, weight: weight)
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: MenuMetrics.highlightInset),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -MenuMetrics.highlightInset),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        layer?.cornerCurve = .circular
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layer?.cornerRadius = bounds.height / 2
        layer?.cornerCurve = .circular
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func applyColors() {
        let scale = max(window?.backingScaleFactor ?? 2, 1)
        let hairline = Borders.drawsLines ? Metrics.lineWidth(1 / scale) : 0
        performWithTheme {
            switch tier {
            case .max:
                label.textColor = Palette.textOnPrimary
                layer?.backgroundColor = Palette.textPrimary.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            case .pro:
                label.textColor = Palette.hasChosenAccent ? Palette.litGlyph : Palette.textSecondary
                let fill = Palette.hasChosenAccent
                    ? Palette.accentFill.withAlphaComponent(0.14).onByteAlpha
                    : Palette.badgeFill
                layer?.backgroundColor = fill.cgColor
                layer?.borderWidth = hairline
                layer?.borderColor = (Palette.hasChosenAccent
                    ? Palette.litGlyph.withAlphaComponent(0.32)
                    : Palette.groupStroke).cgColor
            case .plus, .team:
                label.textColor = Palette.textPrimary
                layer?.backgroundColor = Palette.badgeFill.cgColor
                layer?.borderWidth = hairline
                layer?.borderColor = Palette.groupStroke.cgColor
            case .free, .neutral:
                label.textColor = Palette.textSecondary
                layer?.backgroundColor = Palette.hoverFill.cgColor
                layer?.borderWidth = hairline
                layer?.borderColor = Palette.separator.cgColor
            }
        }
    }
}
