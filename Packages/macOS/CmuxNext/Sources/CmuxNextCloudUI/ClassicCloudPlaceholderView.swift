import AppKit
import CmuxNextDesign

/// What the Cloud v1 pane shows in place of the list: it waits, it failed, there is no machine yet, or the account has no plan.
final class ClassicCloudPlaceholderView: NSView {
    nonisolated struct Content: Equatable, Sendable {
        /// Its SF Symbol; empty: a spinner.
        var symbol = ""
        var title = "", detail = "", button = "", note = ""
        var isFailure = false
    }

    var onPress: (() -> Void)?
    private(set) var content = Content()
    private let icon = NSImageView()
    private let spinner = StatusIndicatorView.spinner()
    private let title = NSTextField(wrappingLabelWithString: ""), detail = NSTextField(wrappingLabelWithString: ""), note = NSTextField(wrappingLabelWithString: "")
    private let button = ThemedBezelButton(frame: .zero)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("cmux.classicCloud.placeholder")
        button.target = self
        button.action = #selector(pressed)
        button.setAccessibilityIdentifier("cmux.classicCloud.placeholder.button")
        for label in [title, detail, note] {
            label.alignment = .center
            label.isSelectable = true // a failure can be copied
            label.focusRingType = .none
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let stack = NSStackView(views: [icon, spinner, title, detail, button, note])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = Metrics.space4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: centerYAnchor), stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space6),
            spinner.widthAnchor.constraint(equalToConstant: 16), spinner.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ next: Content?) {
        isHidden = next == nil
        let next = next ?? Content(symbol: "cloud")
        content = next
        let waits = next.symbol.isEmpty
        icon.isHidden = waits
        icon.image = waits ? nil : .icon(symbol: next.symbol, size: 30)
        spinner.isHidden = !waits
        spinner.spin(waits)
        for (label, text) in [(title, next.title), (detail, next.detail), (note, next.note)] {
            label.stringValue = text
            label.isHidden = text.isEmpty
        }
        button.title = next.button
        button.isHidden = next.button.isEmpty
        applyColors()
    }

    @objc private func pressed() { onPress?() }

    func applyColors() {
        performWithTheme {
            (title.font, title.textColor) = (Typography.bodyEmphasized, content.isFailure ? Palette.danger : Palette.textPrimary)
            (detail.font, detail.textColor) = (Typography.body, Palette.textSecondary)
            (note.font, note.textColor) = (Typography.caption, Palette.textTertiary)
            icon.contentTintColor = Palette.textTertiary
        }
    }
}
