package import AppKit
import CmuxNextDesign

/// One Find result: the matching line, and the file and line number under it.
package final class FindResultCell: NSTableCellView {
    struct DisplayedMatch: Equatable {
        let relativePath: String
        let line: Int
        let preview: String
    }

    private let preview = NSTextField(labelWithString: "")
    private let location = NSTextField(labelWithString: "")
    private(set) var appliedMatch: DisplayedMatch?

    package init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        preview.font = Typography.body
        preview.lineBreakMode = .byTruncatingTail
        location.font = Typography.caption
        location.textColor = .secondaryLabelColor
        location.lineBreakMode = .byTruncatingMiddle
        for view in [preview, location] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space3),
            preview.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space2),
            preview.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space1),
            location.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            location.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space2),
            location.topAnchor.constraint(equalTo: preview.bottomAnchor),
        ])
        textField = preview
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Runs after each layout pass of this cell (the list's work meter counts it).
    package var onLayout: (@MainActor () -> Void)?

    package override func layout() {
        super.layout()
        onLayout?()
    }

    package func show(_ match: RipgrepMatch) {
        let key = DisplayedMatch(relativePath: match.relativePath, line: match.line, preview: match.preview)
        guard appliedMatch != key else { return }
        appliedMatch = key
        if preview.stringValue != match.preview { preview.stringValue = match.preview }
        let loc = "\(match.relativePath):\(match.line)"
        if location.stringValue != loc { location.stringValue = loc }
        setAccessibilityLabel("\(loc) \(match.preview)")
    }
}
