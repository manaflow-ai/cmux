import AppKit
import CmuxNextDesign

/// One display or window of the list picker: its name, its size, the selection fill when picked.
final class ScreenShareSourceRow: ClickableButton {
    var id = ""
    var isSelected = false { didSet { updateLook() } }
    /// Set by the picker (its rows' pixel-aligned height).
    private(set) lazy var height = heightAnchor.constraint(equalToConstant: 0)
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let detailLabel = ChromeLabel(labelWithString: "")
    private var hover: PointerHover?

    init(title: String, detail: String, height rowHeight: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        self.title = ""
        wantsLayer = true
        titleLabel.stringValue = title
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.stringValue = detail
        for label in [titleLabel, detailLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let inset = BrowserMetrics.itemSpacing
        height.constant = rowHeight
        NSLayoutConstraint.activate([
            height,
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            detailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: inset),
            detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(detail.isEmpty ? title : "\(title), \(detail)")
        hover = PointerHover(self) { [weak self] _ in self?.updateLook() }
        updateLook()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLook()
    }

    private func updateLook() {
        performWithTheme {
            titleLabel.font = isSelected ? BrowserMetrics.emphasizedFont : BrowserMetrics.bodyFont
            detailLabel.font = BrowserMetrics.captionFont
            titleLabel.textColor = Palette.textPrimary
            // On the selection fill the size reads in the row's own text color; the secondary gray nearly vanished there.
            detailLabel.textColor = isSelected ? Palette.textPrimary : Palette.textSecondary
            let fill = isSelected ? Palette.selectionFill : (hover?.isHovering ?? false) ? Palette.hoverFill : .clear
            layer?.backgroundColor = fill.cgColor
            layer?.cornerRadius = Metrics.buttonCornerRadius
        }
        setAccessibilityValue(isSelected)
    }
}

/// How the picker names the helper's sources: one display is the Entire Screen; several are numbered, main
/// first; a window is its title. The name is also the label Chromium gives the page's track.
struct ScreenShareSourceNames {
    private var numbers: [String: Int] = [:]

    init(_ sources: [BrowserCaptureSource]) {
        let displays = sources.filter { $0.kind == .display }
        if displays.count > 1 {
            for (index, display) in displays.enumerated() { numbers[display.id] = index + 1 }
        }
    }

    func title(of source: BrowserCaptureSource) -> String {
        switch source.kind {
        case .window: source.title
        case .display:
            numbers[source.id].map { source.isMain ? Strings.screenShareMainScreen($0) : Strings.screenShareScreen($0) }
                ?? Strings.screenShareEntireScreen
        }
    }

    /// A display's size; nothing for a window.
    func detail(of source: BrowserCaptureSource) -> String {
        source.kind == .display && source.width > 0 ? Strings.screenShareSize(width: source.width, height: source.height) : ""
    }

    func label(of source: BrowserCaptureSource) -> String { title(of: source) }
}

/// The gap between the displays and the windows, with a hairline across its middle.
final class ScreenShareGroupGap: NSView {
    private let line = HairlineView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        let inset = BrowserMetrics.itemSpacing
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            line.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
