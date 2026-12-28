import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A column of rows (one line, except a sentence to read, which wraps) under a machine (workspaces and what they hold, ports, terminals, displays, gauges): a
/// chevron when it opens, an icon, a title, a quiet detail, a click, a right-click menu, and buttons under the pointer. Rows are kept by id, so an
/// update never takes one from under the pointer.
final class ClassicCloudRowList: NSStackView {
    /// Classic's compact tree: 22 pt rows, 10 pt a level, a 16 pt chevron slot 2 pt before a 16 pt icon slot, 4 pt to the title.
    static let rowHeight: CGFloat = 22, levelStep: CGFloat = 10, slot: CGFloat = 16, chevronGap: CGFloat = 2, iconGap: CGFloat = 4

    nonisolated struct Item: Identifiable, Equatable, Sendable {
        let id, title: String
        var detail = ""
        /// Its SF Symbol; empty: none, and the title starts where the icon would.
        var icon = ""
        /// Where its icon starts, from the row's edge.
        var indent: CGFloat = 8
        /// Its accessibility identifier; empty: none.
        var identifier = ""
        /// False: a line to read (a gauge, "No ports"), not to press.
        var isPressable = true
        /// A quiet title: a line to read, or a create row.
        var isQuiet = false
        /// Whether its chevron is open; nil: it holds nothing.
        var isOpen: Bool?
        /// The title stands out: the workspace the window shows.
        var isCurrent = false
        /// What the pointer reads over it; empty: nothing.
        var toolTip = ""
        /// What it offers under the pointer, in order.
        var buttons: [Button] = []
        /// Whether it can be pulled into a pane.
        var isDraggable = false
    }

    /// A small button at a row's end, there while the pointer is over the row. The row's menu has the same verb.
    nonisolated struct Button: Equatable, Sendable { let id, label, symbol: String }

    /// One row: its press target, and its chevron beside it.
    private final class Row: NSView {
        let button = ClassicCloudPressButton(label: "")
        let chevron = ClassicCloudPressButton(label: "")
        let icon = NSImageView()
        let title = NSTextField(labelWithString: ""), detail = NSTextField(labelWithString: "")
        private lazy var iconLeading = icon.leadingAnchor.constraint(equalTo: leadingAnchor)
        private lazy var titleLeading = title.leadingAnchor.constraint(equalTo: leadingAnchor)
        private let hoverButtons = NSStackView()
        private var shownButtons: [Button] = []
        var onButton: ((String) -> Void)?

        init() {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            for label in [title, detail] { label.lineBreakMode = .byTruncatingTail }
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detail.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            hoverButtons.spacing = 0
            hoverButtons.isHidden = true
            hoverButtons.translatesAutoresizingMaskIntoConstraints = false
            button.onHover = { [weak self] in self?.pointer(isOver: $0) }
            buttonsGone = hoverButtons.widthAnchor.constraint(equalToConstant: 0)
            for view in [icon, title, detail] {
                view.translatesAutoresizingMaskIntoConstraints = false
                button.addSubview(view)
            }
            chevron.imagePosition = .imageOnly
            addSubview(button)
            addSubview(chevron)
            addSubview(hoverButtons)
            buttonsGone?.isActive = true
            let oneLine = heightAnchor.constraint(equalToConstant: ClassicCloudRowList.rowHeight)
            oneLine.priority = .defaultLow
            NSLayoutConstraint.activate([
                oneLine, heightAnchor.constraint(greaterThanOrEqualToConstant: ClassicCloudRowList.rowHeight),
                title.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 2),
                button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
                button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
                button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor),
                iconLeading, icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: ClassicCloudRowList.slot), icon.heightAnchor.constraint(equalToConstant: ClassicCloudRowList.slot),
                chevron.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -ClassicCloudRowList.chevronGap),
                chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
                chevron.widthAnchor.constraint(equalToConstant: ClassicCloudRowList.slot), chevron.heightAnchor.constraint(equalToConstant: ClassicCloudRowList.slot),
                titleLeading, title.centerYAnchor.constraint(equalTo: centerYAnchor),
                // As in classic, the detail follows the title instead of the far edge.
                detail.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: Metrics.space2),
                detail.trailingAnchor.constraint(lessThanOrEqualTo: hoverButtons.leadingAnchor, constant: -Metrics.space1),
                hoverButtons.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Metrics.space1),
                hoverButtons.centerYAnchor.constraint(equalTo: centerYAnchor),
                detail.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        /// Holds the buttons at no width while the pointer is elsewhere, so a title has the whole row.
        private var buttonsGone: NSLayoutConstraint?

        private func pointer(isOver: Bool) {
            let shows = isOver && !shownButtons.isEmpty
            buttonsGone?.isActive = !shows
            hoverButtons.isHidden = !shows
        }

        /// Classic's guidance under a tab wraps: a sentence cut short tells nobody what to do.
        private var wraps = false

        override func layout() {
            let width = wraps ? max(1, bounds.width - titleLeading.constant - 3 * Metrics.space2) : 0
            if title.preferredMaxLayoutWidth != width { title.preferredMaxLayoutWidth = width }
            super.layout()
        }

        private func show(_ buttons: [Button]) {
            guard buttons != shownButtons else { return }
            shownButtons = buttons
            hoverButtons.arrangedSubviews.forEach { $0.removeFromSuperview() } // visible-only: one row's own hover buttons, three at most
            for button in buttons {
                let view = ClassicCloudPressButton(label: button.label, image: .icon(symbol: button.symbol, size: 11))
                view.themedToolTip = button.label
                view.setAccessibilityIdentifier("cmux.classicCloud.row.\(button.id)")
                view.onPress = { [weak self] in self?.onButton?(button.id) }
                hoverButtons.addArrangedSubview(view)
                NSLayoutConstraint.activate([view.widthAnchor.constraint(equalToConstant: 20), view.heightAnchor.constraint(equalToConstant: 20)])
            }
            if buttons.isEmpty { pointer(isOver: false) }
        }

        func show(_ item: Item) {
            show(item.buttons)
            button.themedToolTip = item.toolTip.isEmpty ? nil : item.toolTip
            (title.stringValue, detail.stringValue) = (item.title, item.detail)
            icon.image = item.icon.isEmpty ? nil : .icon(symbol: item.icon, size: 14)
            iconLeading.constant = item.indent
            titleLeading.constant = item.indent + (item.icon.isEmpty ? 0 : ClassicCloudRowList.slot + ClassicCloudRowList.iconGap)
            let name = item.detail.isEmpty ? item.title : "\(item.title), \(item.detail)"
            button.isEnabled = item.isPressable
            button.isSelected = item.isCurrent
            button.setAccessibilitySelected(item.isCurrent)
            wraps = !item.isPressable && item.detail.isEmpty
            title.usesSingleLineMode = !wraps
            title.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
            title.maximumNumberOfLines = wraps ? 0 : 1
            needsLayout = true
            button.setAccessibilityLabel(name)
            button.setAccessibilityIdentifier(item.identifier)
            chevron.isHidden = item.isOpen == nil
            chevron.image = .icon(symbol: item.isOpen == true ? "chevron.down" : "chevron.right", size: 11)
            chevron.setAccessibilityLabel(item.title)
            chevron.setAccessibilityIdentifier(item.isOpen == nil || item.identifier.isEmpty ? "" : item.identifier + ".toggle")
        }

        func applyColors(_ item: Item) {
            button.paint()
            title.font = item.isCurrent ? Typography.bodyEmphasized : Typography.body
            for case let view as ClassicCloudPressButton in hoverButtons.arrangedSubviews { view.contentTintColor = Palette.textSecondary }
            title.textColor = item.isQuiet ? Palette.textTertiary : Palette.textPrimary
            detail.font = Typography.caption
            detail.textColor = Palette.textTertiary
            icon.contentTintColor = item.isQuiet ? Palette.textTertiary : Palette.textSecondary
            chevron.contentTintColor = Palette.textTertiary
        }
    }

    var onPress: ((String) -> Void)?
    /// A press on a row's chevron.
    var onToggle: ((String) -> Void)?
    var menuFor: ((String) -> NSMenu?)?
    /// A press on a row's button: the row, then the button.
    var onButton: ((String, String) -> Void)?
    /// A row was pulled.
    var onDrag: ((String, NSEvent, NSView) -> Void)?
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
        let kept = Set(next.map(\.id))
        for (id, row) in rows where !kept.contains(id) {
            row.removeFromSuperview()
            rows[id] = nil
        }
        for (index, item) in next.enumerated() {
            let row = rows[item.id] ?? makeRow(item.id)
            row.show(item)
            row.button.onDrag = item.isDraggable ? { [weak self, weak row] event in if let row { self?.onDrag?(item.id, event, row) } } : nil
            guard !arrangedSubviews.indices.contains(index) || arrangedSubviews[index] !== row else { continue }
            insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        applyColors()
    }

    private func makeRow(_ id: String) -> Row {
        let row = Row()
        row.button.onPress = { [weak self] in self?.onPress?(id) }
        row.button.menuOnRightClick = { [weak self] in self?.menuFor?(id) }
        row.onButton = { [weak self] in self?.onButton?(id, $0) }
        row.chevron.onPress = { [weak self] in self?.onToggle?(id) }
        rows[id] = row
        return row
    }

    func applyColors() {
        performWithTheme { for item in items { rows[item.id]?.applyColors(item) } }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}
