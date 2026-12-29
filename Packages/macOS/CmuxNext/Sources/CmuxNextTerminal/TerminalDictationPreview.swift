public import AppKit
import CmuxNextDesign

/// The live hypothesis shown while terminal dictation is recording. It is
/// deliberately click-through so the terminal remains the input target.
public final class TerminalDictationPreview: NSView {
    private let label = ThemedLabel(labelWithString: "")
    private let glass = Glass.makeOverlayPanel(cornerRadius: Metrics.surfaceCornerRadius, interactive: false, tone: .neutralGlass(.transient))
    private var appliedVolatileText: String?
    var textApplyCount = 0

    private static func labelColor() -> NSColor { // theme-scoped
        Palette.toastText(.secondary)
    }

    public init() {
        super.init(frame: .zero)
        glass.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: TypeScale.detail, weight: TypeScale.emphasis)
        // Fitted to the toast glass it draws on, in the theme's tint.
        label.themeColor = Self.labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(label)
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -6),
            widthAnchor.constraint(lessThanOrEqualToConstant: 480),
        ])
        isHidden = true
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The terminal underneath remains clickable and focusable.
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public func show(volatileText: String) {
        if !isHidden, appliedVolatileText == volatileText { return }
        appliedVolatileText = volatileText
        textApplyCount += 1
        let text = volatileText.isEmpty ? "Listening…" : "Listening… \(volatileText)"
        if label.stringValue != text { label.stringValue = text }
        setAccessibilityLabel(text)
        if isHidden { isHidden = false }
    }

    public func hide() {
        guard !isHidden || appliedVolatileText != nil || !label.stringValue.isEmpty else { return }
        appliedVolatileText = nil
        if !isHidden { isHidden = true }
        if !label.stringValue.isEmpty { label.stringValue = "" }
    }
}
