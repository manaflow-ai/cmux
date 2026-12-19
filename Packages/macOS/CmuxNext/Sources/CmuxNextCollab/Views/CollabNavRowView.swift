public import AppKit
import CmuxNextDesign

/// Single interactive navigation row with constant font weight, `ChromeHover` fill-only press,
/// and a fixed-width `tabular-nums` unread badge slot that never shifts layout.
final class CollabNavRowView: NSView {
    enum DotTone {
        case success
        case attention
        case danger
        case muted
    }

    var onPress: (() -> Void)?

    private var chromeHover: ChromeHover?
    private let iconView = NSImageView()
    private let dotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let unreadBadge = NSTextField(labelWithString: "")
    private let dotTone: DotTone?
    private let isSelectedRow: Bool
    private let isEmphasizedRow: Bool

    init(
        title: String,
        symbolName: String?,
        badgeText: String?,
        unreadCount: Int,
        statusDot: DotTone?,
        isSelected: Bool,
        isEmphasized: Bool
    ) {
        dotTone = statusDot
        isSelectedRow = isSelected
        isEmphasizedRow = isEmphasized
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        let hover = ChromeHover(self, cornerRadius: Metrics.insetCornerRadius)
        hover.state.selected = isSelected
        hover.followPointer()
        chromeHover = hover

        let rowStack = NSStackView()
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = Metrics.space2
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        if statusDot != nil {
            dotView.wantsLayer = true
            dotView.layer?.cornerRadius = 3.5
            dotView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dotView.widthAnchor.constraint(equalToConstant: 7),
                dotView.heightAnchor.constraint(equalToConstant: 7),
            ])
            rowStack.addArrangedSubview(dotView)
        } else if let symbolName {
            let cfg = NSImage.SymbolConfiguration(pointSize: Metrics.smallIconSize, weight: .regular)
            let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?.withSymbolConfiguration(cfg)
            img?.isTemplate = true
            iconView.image = img
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 14),
                iconView.heightAnchor.constraint(equalToConstant: 14),
            ])
            rowStack.addArrangedSubview(iconView)
        }

        // Constant weight across hover/select/unread per emil-ui-polish #2; state signaled by color + badge.
        titleLabel.font = Typography.body
        titleLabel.stringValue = title
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        rowStack.addArrangedSubview(titleLabel)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rowStack.addArrangedSubview(spacer)

        if let badgeText, !badgeText.isEmpty {
            badgeLabel.font = Typography.caption
            badgeLabel.stringValue = badgeText
            badgeLabel.lineBreakMode = .byTruncatingTail
            badgeLabel.maximumNumberOfLines = 1
            badgeLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            badgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            badgeLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 82).isActive = true
            rowStack.addArrangedSubview(badgeLabel)
        }

        if unreadCount > 0 {
            unreadBadge.font = Typography.captionDigits
            unreadBadge.stringValue = unreadCount > 99 ? "99+" : "\(unreadCount)"
            unreadBadge.alignment = .center
            unreadBadge.wantsLayer = true
            unreadBadge.layer?.cornerRadius = 8
            unreadBadge.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                unreadBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
                unreadBadge.heightAnchor.constraint(equalToConstant: 16),
            ])
            rowStack.addArrangedSubview(unreadBadge)
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: max(28, Metrics.sidebarRowHeight)),
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
            rowStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        chromeHover?.layout()
    }

    override func mouseDown(with event: NSEvent) {
        guard onPress != nil else { return }
        chromeHover?.state.pressed = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard onPress != nil else { return }
        let local = convert(event.locationInWindow, from: nil)
        chromeHover?.state.pressed = bounds.contains(local)
    }

    override func mouseUp(with event: NSEvent) {
        guard onPress != nil else { return }
        let local = convert(event.locationInWindow, from: nil)
        chromeHover?.state.pressed = false
        if bounds.contains(local) { onPress?() }
    }

    func applyTheme() {
        performWithTheme {
            chromeHover?.refresh(animated: false)
            titleLabel.textColor = isEmphasizedRow ? Palette.textPrimary : Palette.textSecondary
            iconView.contentTintColor = isSelectedRow ? Palette.textPrimary : Palette.textSecondary
            badgeLabel.textColor = Palette.textTertiary
            unreadBadge.layer?.backgroundColor = Palette.statusUnread.cgColor
            unreadBadge.textColor = Palette.highlightText
            if let dotTone {
                switch dotTone {
                case .success: dotView.layer?.backgroundColor = Palette.success.cgColor
                case .attention: dotView.layer?.backgroundColor = Palette.attention.cgColor
                case .danger: dotView.layer?.backgroundColor = Palette.danger.cgColor
                case .muted: dotView.layer?.backgroundColor = Palette.textTertiary.cgColor
                }
            }
        }
    }
}
