package import AppKit
package import CmuxNextDesign

/// One Find result: the matching line, and the file and line number under it.
package final class FindResultCell: NSTableCellView {
    private let preview = ChromeLabel(labelWithString: "")
    private let location = ChromeLabel(labelWithString: "")

    package init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        preview.font = Typography.body
        preview.lineBreakMode = .byTruncatingTail
        location.font = Typography.caption
        location.lineBreakMode = .byTruncatingMiddle
        for view in [preview, location] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        applyTextColors()
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space3),
            preview.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space2),
            preview.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space1),
            location.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            location.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space2),
            location.topAnchor.constraint(equalTo: preview.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Runs after each layout pass of this cell (the list's work meter counts it).
    package var onLayout: (@MainActor () -> Void)?

    /// A selected source-list row draws both lines in the selection's text color
    /// (a ``ChromeLabel`` does not follow `backgroundStyle` by itself).
    package override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyTextColors() }
    }

    private func applyTextColors() {
        let emphasized = backgroundStyle == .emphasized
        preview.textColor = emphasized ? .alternateSelectedControlTextColor : .labelColor
        location.textColor = emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }

    package override func layout() {
        super.layout()
        onLayout?()
    }

    package func show(_ match: RipgrepMatch) {
        preview.stringValue = match.preview
        location.stringValue = "\(match.relativePath):\(match.line)"
        setAccessibilityLabel("\(match.relativePath):\(match.line) \(match.preview)")
    }
}
