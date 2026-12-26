import AppKit
import CmuxNextDesign

/// A column of one-line rows under a machine (workspaces, ports, terminals, gauges): a title, a quiet detail at its end, a
/// click and a right-click menu. Rows are kept by id, so an update never takes one from under the pointer.
final class ClassicCloudRowList: NSStackView {
    static let rowHeight: CGFloat = 26

    nonisolated struct Item: Identifiable, Equatable, Sendable {
        let id, title: String
        var detail = ""
        /// Where the title starts, from the row's edge.
        var indent: CGFloat = 8
        /// Its accessibility identifier; empty: none.
        var identifier = ""
        /// False: a line to read (a gauge, "No ports"), not to press.
        var isPressable = true
    }

    private struct Row {
        let button: ClassicCloudPressButton
        let title, detail: NSTextField
        let leading: NSLayoutConstraint
    }

    var onPress: ((String) -> Void)?
    var menuFor: ((String) -> NSMenu?)?
    private(set) var items: [Item] = []
    private var rows: [String: Row] = [:]

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ next: [Item]) {
        guard next != items else { return }
        items = next
        for (id, row) in rows where !next.contains(where: { $0.id == id }) {
            row.button.removeFromSuperview()
            rows[id] = nil
        }
        for (index, item) in next.enumerated() {
            let row = rows[item.id] ?? makeRow(item.id)
            row.title.stringValue = item.title
            row.detail.stringValue = item.detail
            row.leading.constant = item.indent
            row.button.isEnabled = item.isPressable
            row.button.setAccessibilityLabel(item.detail.isEmpty ? item.title : "\(item.title), \(item.detail)")
            row.button.setAccessibilityIdentifier(item.identifier)
            guard arrangedSubviews.firstIndex(of: row.button) != index else { continue }
            insertArrangedSubview(row.button, at: index)
            row.button.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        applyColors()
    }

    private func makeRow(_ id: String) -> Row {
        let button = ClassicCloudPressButton(label: "")
        button.onPress = { [weak self] in self?.onPress?(id) }
        button.menuOnRightClick = { [weak self] in self?.menuFor?(id) }
        let title = NSTextField(labelWithString: ""), detail = NSTextField(labelWithString: "")
        for label in [title, detail] {
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(label)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentHuggingPriority(.required, for: .horizontal)
        let leading = title.leadingAnchor.constraint(equalTo: button.leadingAnchor)
        NSLayoutConstraint.activate([
            button.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            leading, title.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: Metrics.space2),
            detail.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Metrics.space2),
            detail.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        let row = Row(button: button, title: title, detail: detail, leading: leading)
        rows[id] = row
        return row
    }

    func applyColors() {
        performWithTheme {
            for row in rows.values {
                row.title.font = Typography.body
                row.title.textColor = Palette.textSecondary
                row.detail.font = Typography.caption
                row.detail.textColor = Palette.textTertiary
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}
