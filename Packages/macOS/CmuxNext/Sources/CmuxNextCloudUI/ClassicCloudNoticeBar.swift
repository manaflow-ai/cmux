import AppKit
import CmuxNextDesign

/// Why the list under it may be out of date, with a way to read it again. It is dismissed until the reason changes, and the
/// machines stay listed.
final class ClassicCloudNoticeBar: NSView {
    var onRefresh: (() -> Void)?
    private var dismissed = ""
    private(set) var message = ""
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let refresh = ClassicCloudPressButton(label: ClassicCloudStrings.refresh, image: .icon(symbol: "arrow.clockwise", size: 12))
    private let close = ClassicCloudPressButton(label: ClassicCloudStrings.dismiss, image: .icon(symbol: "xmark", size: 11))
    private lazy var gone = heightAnchor.constraint(equalToConstant: 0)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = true
        setAccessibilityIdentifier("cmux.classicCloud.notice")
        icon.image = .icon(symbol: "exclamationmark.triangle", size: 12)
        label.maximumNumberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refresh.themedToolTip = ClassicCloudStrings.refresh
        close.themedToolTip = ClassicCloudStrings.dismiss
        refresh.onPress = { [weak self] in self?.onRefresh?() }
        close.onPress = { [weak self] in
            guard let self else { return }
            dismissed = message
            show(message)
        }
        for view in [icon, label, refresh, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let bottom = label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space2)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Metrics.space2),
            label.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2), bottom,
            label.trailingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: -Metrics.space2),
            refresh.trailingAnchor.constraint(equalTo: close.leadingAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),
        ] + [refresh, close].flatMap { [$0.widthAnchor.constraint(equalToConstant: 20), $0.heightAnchor.constraint(equalToConstant: 20),
                                       $0.centerYAnchor.constraint(equalTo: centerYAnchor)] })
        show("")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// An empty `text`: nothing is wrong, and a dismissed reason may show again.
    func show(_ text: String) {
        message = text
        if text.isEmpty { dismissed = "" }
        label.stringValue = text
        themedToolTip = text.isEmpty ? nil : text
        isHidden = text.isEmpty || text == dismissed
        gone.isActive = isHidden
    }

    func applyColors() {
        performWithTheme {
            (label.font, label.textColor) = (Typography.caption, Palette.textSecondary)
            icon.contentTintColor = .systemOrange
            for view in [refresh, close] { view.contentTintColor = Palette.textSecondary }
        }
    }
}
