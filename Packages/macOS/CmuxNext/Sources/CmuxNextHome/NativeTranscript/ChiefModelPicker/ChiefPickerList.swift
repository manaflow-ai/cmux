import AppKit
import CmuxNextDesign

/// A scrolling list of ``ChiefPickerRow``s with one highlight the pointer and the arrow keys share. It never
/// animates: keyboard moves are instant, as a menu's are.
final class ChiefPickerList: NSView {
    private let scroll = NSScrollView()
    private let document = ChiefPickerFlippedView()
    private let empty = ChromeLabel(labelWithString: "")
    private(set) var rows: [ChiefPickerRow] = []
    private var ink = HomeChiefOnboardingInk.dark
    /// The highlighted row's entry id; nil: none.
    private(set) var highlighted: String?
    var onPick: (String) -> Void = { _ in }
    /// The row's inset from the list's edges, and the gap between rows.
    var inset: CGFloat = 6 { didSet { needsLayout = true } }
    var rowRadius: CGFloat = 7 { didSet { for row in rows { row.radius = rowRadius } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.documentView = document
        scroll.contentView.drawsBackground = false
        addSubview(scroll)
        empty.isHidden = true
        empty.font = .systemFont(ofSize: TypeScale.Base.detail)
        empty.alignment = .center
        addSubview(empty)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `entries`; `emptyText` when there are none. The highlight stays on its entry when it is still listed,
    /// else moves to the picked one, else the first.
    func setEntries(_ entries: [ChiefPickerEntry], emptyText: String) {
        if entries != rows.map(\.entry) {
            for row in rows { row.removeFromSuperview() }
            rows = entries.map { entry in
                let row = ChiefPickerRow(entry: entry)
                row.radius = rowRadius
                row.applyInk(ink)
                row.onHover = { [weak self] in self?.highlight(entry.id) }
                row.onClick = { [weak self] in self?.onPick(entry.id) }
                document.addSubview(row)
                return row
            }
        }
        empty.stringValue = emptyText
        empty.isHidden = !entries.isEmpty
        let keep = highlighted.flatMap { id in entries.contains { $0.id == id } ? id : nil }
        highlight(keep ?? entries.first { $0.isSelected }?.id ?? entries.first?.id, scrolls: keep == nil)
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        for row in rows { row.applyInk(ink) }
        empty.textColor = ink.tertiary
    }

    /// Highlights entry `id` (nil: none), and scrolls it into view when `scrolls`.
    func highlight(_ id: String?, scrolls: Bool = false) {
        highlighted = id
        for row in rows { row.isHighlighted = row.entry.id == id }
        if scrolls, let row = rows.first(where: { $0.entry.id == id }) { scrollToVisible(row) }
    }

    /// Moves the highlight `step` rows (Up -1, Down +1), stopping at the ends, and keeps it in view.
    func moveHighlight(_ step: Int) {
        guard !rows.isEmpty else { return }
        let ids = rows.map(\.entry.id)
        let current = highlighted.flatMap { ids.firstIndex(of: $0) }
        let next = current.map { min(max($0 + step, 0), ids.count - 1) } ?? (step > 0 ? 0 : ids.count - 1)
        highlight(ids[next], scrolls: true)
    }

    /// Picks the highlighted entry (Return); false with none.
    @discardableResult
    func pickHighlighted() -> Bool {
        guard let highlighted else { return false }
        onPick(highlighted)
        return true
    }

    private func scrollToVisible(_ row: ChiefPickerRow) {
        document.scrollToVisible(row.frame.insetBy(dx: 0, dy: -inset))
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let width = scroll.contentSize.width
        var y = inset
        for row in rows {
            row.frame = CGRect(x: inset, y: y, width: max(0, width - 2 * inset), height: ChiefPickerRow.height)
            y += ChiefPickerRow.height + 1
        }
        document.frame = CGRect(x: 0, y: 0, width: width, height: max(scroll.contentSize.height, y + inset - 1))
        let size = empty.naturalSize
        empty.frame = CGRect(x: inset, y: inset + 6, width: max(0, bounds.width - 2 * inset), height: size.height)
    }
}

/// A flipped plain view: a list's document, rows from the top.
final class ChiefPickerFlippedView: NSView {
    nonisolated override var isFlipped: Bool { true }
}
