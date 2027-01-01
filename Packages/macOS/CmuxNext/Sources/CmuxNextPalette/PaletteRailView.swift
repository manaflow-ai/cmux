import AppKit
import CmuxNextDesign

/// The v2 rail (`PaletteV2Look.rail`), left of the list in the list's band: All, then each group the query's rows
/// have, its row count at the right (a mega menu's categories); the chosen one is a filled rounded pill like the
/// selected row. A click or ⌥↑ / ⌥↓ (``step(for:)``) narrows the list to that group. Rows are reused and only
/// restyled when the entries or the choice change; nothing animates.
final class PaletteRailView: NSView {
    var onChoose: ((PaletteV2Group?) -> Void)?
    private var entries: [PaletteV2RailEntry] = []
    private var chosen: PaletteV2Group?
    private var rowViews: [PaletteRailRowView] = []

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
    }

    required init?(coder: NSCoder) { nil }

    /// The rail step a key-down asks for: ⌥↑ the entry above, ⌥↓ the one below. Nil for any other key (the
    /// palette binds no ⌥-arrow; plain Left and Right move the caret or walk a tree page).
    static func step(for event: NSEvent) -> Int? {
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .option else { return nil }
        switch event.keyCode {
        case 126: return -1
        case 125: return 1
        default: return nil
        }
    }

    func update(entries: [PaletteV2RailEntry], chosen: PaletteV2Group?) {
        guard entries != self.entries || chosen != self.chosen else { return }
        self.entries = entries
        self.chosen = chosen
        while rowViews.count < entries.count {
            let row = PaletteRailRowView(frame: .zero)
            addSubview(row)
            rowViews.append(row)
        }
        for (index, row) in rowViews.enumerated() {
            guard entries.indices.contains(index) else {
                if !row.isHidden { row.isHidden = true }
                continue
            }
            if row.isHidden { row.isHidden = false }
            row.configure(entries[index], isChosen: entries[index].group == chosen)
            row.onClick = { [weak self] in self?.choose(at: index) }
        }
        needsLayout = true
    }

    private func choose(at index: Int) {
        guard entries.indices.contains(index) else { return }
        onChoose?(entries[index].group)
    }

    override func layout() {
        super.layout()
        // The list's own inset above the first row and at the rows' sides; the list column's rows keep theirs.
        let inset = PaletteLayout.listInset
        let height = PaletteLayout.rowHeight
        var y = inset
        let rowWidth = max(0, bounds.width - inset)
        for row in rowViews where !row.isHidden {
            let nextFrame = NSRect(x: inset, y: y, width: rowWidth, height: height)
            if row.frame != nextFrame { row.frame = nextFrame }
            y += height
        }
    }
}

/// One rail entry: its title on the left, its count right-aligned, the chosen one on the selection fill.
final class PaletteRailRowView: NSView {
    private struct LayoutKey: Equatable {
        let size: CGSize
        let side: CGFloat
        let gap: CGFloat
        let countWidth: CGFloat
        let countHeight: CGFloat
        let titleHeight: CGFloat
        let scale: CGFloat
    }

    var onClick: (() -> Void)?
    private let title = PaletteText.label(Typography.body)
    private let count = PaletteText.label(Typography.caption, tone: .secondary)
    private var isChosen = false
    private var hasConfigured = false
    private var appliedEntry: PaletteV2RailEntry?
    private var formattedCount: (count: Int, text: String)?
    private var cachedCountMetrics: (text: String, font: NSFont?, scale: CGFloat, width: CGFloat, height: CGFloat)?
    private var cachedTitleHeight: (text: String, font: NSFont?, scale: CGFloat, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    private var cachedChosenPath: (bounds: NSRect, radius: CGFloat, path: NSBezierPath)?
    var formatCount: @MainActor (Int) -> String = { $0.formatted() }
    var measureCountMetrics: @MainActor (NSTextField) -> (width: CGFloat, height: CGFloat) = {
        (PaletteText.fittingWidth($0), PaletteText.height($0))
    }
    var measureTitleHeight: @MainActor (NSTextField) -> CGFloat = { PaletteText.height($0) }
    var onConfigure: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        count.alignment = .right
        addSubview(title)
        addSubview(count)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ entry: PaletteV2RailEntry, isChosen: Bool) {
        if hasConfigured, appliedEntry == entry, self.isChosen == isChosen { return }
        let wasConfigured = hasConfigured
        let previousEntry = appliedEntry
        hasConfigured = true
        appliedEntry = entry
        let text: String
        if let cached = formattedCount, cached.count == entry.count {
            text = cached.text
        } else {
            let formatted = formatCount(entry.count)
            formattedCount = (entry.count, formatted)
            text = formatted
        }
        var layoutDirty = false
        if title.stringValue != entry.title {
            title.stringValue = entry.title
            cachedTitleHeight = nil
            layoutDirty = true
        }
        if count.stringValue != text {
            count.stringValue = text
            cachedCountMetrics = nil
            layoutDirty = true
        }
        if layoutDirty {
            appliedLayoutKey = nil
            needsLayout = true
        }
        let chosenChanged = self.isChosen != isChosen
        if chosenChanged {
            self.isChosen = isChosen
            needsDisplay = true
        }
        if previousEntry?.title != entry.title { setAccessibilityLabel(entry.title) }
        if previousEntry?.count != entry.count { setAccessibilityValue(text) }
        if !wasConfigured || chosenChanged { setAccessibilitySelected(isChosen) }
        onConfigure?()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    func chosenPath(radius: CGFloat) -> NSBezierPath {
        if let cached = cachedChosenPath, cached.bounds == bounds, cached.radius == radius { return cached.path }
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        cachedChosenPath = (bounds, radius, path)
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isChosen else { return }
        performWithTheme {
            Palette.selectionFill.setFill()
            chosenPath(radius: PaletteLayout.rowCornerRadius).fill()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedCountMetrics = nil
        cachedTitleHeight = nil
        appliedLayoutKey = nil
        needsLayout = true
    }

    private func resolvedCountMetrics(scale: CGFloat) -> (width: CGFloat, height: CGFloat) {
        let text = count.stringValue
        let font = count.font
        if let cached = cachedCountMetrics, cached.text == text, cached.font == font, cached.scale == scale {
            return (cached.width, cached.height)
        }
        let metrics = measureCountMetrics(count)
        cachedCountMetrics = (text, font, scale, metrics.width, metrics.height)
        return metrics
    }

    private func resolvedTitleHeight(scale: CGFloat) -> CGFloat {
        let text = title.stringValue
        let font = title.font
        if let cached = cachedTitleHeight, cached.text == text, cached.font == font, cached.scale == scale {
            return cached.height
        }
        let height = measureTitleHeight(title)
        cachedTitleHeight = (text, font, scale, height)
        return height
    }

    override func layout() {
        super.layout()
        let side = Metrics.space4
        let gap = Metrics.space2
        let scale = window?.backingScaleFactor ?? 2
        let (countWidth, countHeight) = resolvedCountMetrics(scale: scale)
        let titleHeight = resolvedTitleHeight(scale: scale)
        let key = LayoutKey(size: bounds.size, side: side, gap: gap, countWidth: countWidth,
                            countHeight: countHeight, titleHeight: titleHeight, scale: scale)
        if appliedLayoutKey == key { return }
        let nextCountFrame = pixelAligned(NSRect(x: bounds.width - side - countWidth, y: (bounds.height - countHeight) / 2,
                                                 width: countWidth, height: countHeight))
        if count.frame != nextCountFrame { count.frame = nextCountFrame }
        let nextTitleFrame = pixelAligned(NSRect(x: side, y: (bounds.height - titleHeight) / 2,
                                                 width: max(0, nextCountFrame.minX - side - gap), height: titleHeight))
        if title.frame != nextTitleFrame { title.frame = nextTitleFrame }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}
