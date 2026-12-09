import AppKit
import CmuxNextDesign

/// The numbers one list of the model picker lays its rows out with.
struct HomeChiefPickerRowMetrics: Equatable {
    var rowHeight: CGFloat = 28
    var headerHeight: CGFloat = 24
    /// From the list's edge to a row's highlight.
    var inset: CGFloat = 5
    /// From the highlight's edge to the row's content.
    var pad: CGFloat = 8
    /// The highlight's radius: the surface's radius less ``inset`` where the list reaches the surface's corner.
    var radius: CGFloat = 8
    var markSide: CGFloat = 14
    /// Keeps the check mark's room on every row, so the details line up.
    var reservesCheck = true
    /// Room between two rows.
    var gap: CGFloat = 0
    /// Rows draw their mark alone, centred (an icon rail); the picked one keeps the selection fill, and the row's
    /// name is its tooltip.
    var iconOnly = false
    /// The picked row keeps the selection fill, as a sidebar's does, and shows no check mark.
    var sidebar = false
}

/// One row: an optional harness mark, the title, a detail at the end, and a check mark on the picked one. The row's
/// frame is its highlight.
final class HomeChiefPickerRowView: NSView {
    private(set) var row: HomeChiefPickerRow
    var metrics: HomeChiefPickerRowMetrics { didSet { if metrics != oldValue { restyle() } } }
    var isHighlighted = false { didSet { if isHighlighted != oldValue { paint() } } }
    /// The keyboard is in this row's column: a rail's or a sidebar's picked row takes a stronger fill.
    var isKeyboardActive = false { didSet { if isKeyboardActive != oldValue { paint() } } }
    var onPress: () -> Void = {}
    private let mark = HomeChiefHarnessMark()
    private let title = ChromeLabel(labelWithString: "")
    private let detail = ChromeLabel(labelWithString: "")
    private let glyph = NSImageView()
    /// An icon row's connection dot.
    private let badge = CALayer()
    private var ink = HomeChiefOnboardingInk.dark

    private static let glyphSide: CGFloat = 12
    private static let badgeSide: CGFloat = 7
    private static let gap: CGFloat = 7

    init(row: HomeChiefPickerRow, metrics: HomeChiefPickerRowMetrics) {
        self.row = row
        self.metrics = metrics
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        for label in [title, detail] {
            label.isSelectable = false
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        detail.alignment = .right
        addSubview(mark)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        badge.cornerRadius = Self.badgeSide / 2 // radius-allow: a dot
        badge.zPosition = 1
        layer?.addSublayer(badge)
        setAccessibilityElement(true)
        restyle()
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    var isSelectable: Bool { row.kind == .item && row.isEnabled }

    func show(_ row: HomeChiefPickerRow) {
        guard row != self.row else { return }
        self.row = row
        restyle()
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        paint()
    }

    private func restyle() {
        let header = row.kind == .header
        layer?.cornerRadius = metrics.radius // radius-allow: the highlight, concentric with the picker's surface
        title.stringValue = row.title
        detail.stringValue = row.detail ?? ""
        detail.isHidden = row.detail == nil
        title.font = header ? .systemFont(ofSize: TypeScale.Base.caption, weight: TypeScale.emphasis)
            : .systemFont(ofSize: row.valueLeads ? TypeScale.Base.detail : TypeScale.Base.body)
        detail.font = .systemFont(ofSize: row.valueLeads ? TypeScale.Base.body : TypeScale.Base.detail)
        mark.harness = row.mark
        mark.isHidden = row.mark == nil
        mark.side = header ? 12 : metrics.markSide
        let checked = row.isOn && !metrics.sidebar
        let symbol = checked ? "checkmark" : row.glyph
        glyph.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: checked ? 10 : 9, weight: .semibold)) }
        glyph.isHidden = symbol == nil || metrics.iconOnly
        if metrics.iconOnly {
            title.isHidden = true
            detail.isHidden = true
            toolTip = [row.title, row.detail].compactMap { $0 }.joined(separator: " · ")
        }
        alphaValue = row.isEnabled ? 1 : 0.45
        setAccessibilityRole(header ? .staticText : .button)
        setAccessibilityLabel([row.title, row.detail].compactMap { $0 }.joined(separator: ", "))
        setAccessibilityEnabled(row.isEnabled)
        if !header { setAccessibilityValue(row.isOn) }
        paint()
        needsLayout = true
    }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // No motion on the highlight: the keys and the pointer move it many times a second.
        let lit = isHighlighted && isSelectable
        let fill: NSColor
        if metrics.iconOnly || metrics.sidebar {
            // The picked row keeps the selection; with the keyboard in the column it is half as strong again, so
            // the place of the keys shows as a fill and never as a ring.
            let selection = ink.selection
            let strong = selection.withAlphaComponent(min(1, selection.alphaComponent * 1.6))
            fill = row.isOn ? (isKeyboardActive ? strong : selection) : lit ? ink.hover : NSColor.clear
        } else {
            fill = lit ? ink.selection : NSColor.clear
        }
        layer?.backgroundColor = fill.cgColor
        badge.isHidden = !metrics.iconOnly || row.badge == nil
        badge.backgroundColor = (row.badge == true ? ink.switchOn : ink.card).cgColor
        badge.borderColor = ink.tertiary.cgColor
        badge.borderWidth = row.badge == true ? 0 : 1
        let header = row.kind == .header
        title.textColor = header || row.valueLeads ? ink.secondary : ink.text
        detail.textColor = row.valueLeads ? ink.text : ink.secondary
        mark.applyInk(header ? ink.secondary : ink.text, dark: ink.isDark)
        glyph.contentTintColor = row.isOn && !metrics.sidebar ? ink.text : ink.secondary
    }

    override func layout() {
        super.layout()
        let mid = bounds.height / 2
        if metrics.iconOnly {
            mark.frame = CGRect(x: ((bounds.width - mark.side) / 2).rounded(), y: (mid - mark.side / 2).rounded(), width: mark.side, height: mark.side)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            badge.frame = CGRect(x: bounds.maxX - Self.badgeSide - 4, y: bounds.maxY - Self.badgeSide - 4, width: Self.badgeSide, height: Self.badgeSide)
            CATransaction.commit()
            return
        }
        var x = metrics.pad
        if row.mark != nil {
            mark.frame = CGRect(x: x, y: (mid - mark.side / 2).rounded(), width: mark.side, height: mark.side)
            x += mark.side + Self.gap
        }
        var end = bounds.width - metrics.pad
        if !glyph.isHidden || (metrics.reservesCheck && row.kind == .item) {
            glyph.frame = CGRect(x: end - Self.glyphSide, y: (mid - Self.glyphSide / 2).rounded(), width: Self.glyphSide, height: Self.glyphSide)
            end -= Self.glyphSide + Self.gap
        }
        let room = max(0, end - x)
        let detailSize = detail.naturalSize, titleSize = title.naturalSize
        // A lever's value may take most of the row; a detail gives the title the room it needs first.
        let detailWidth = detail.isHidden ? 0 : min(ceil(detailSize.width), row.valueLeads ? room * 0.68 : max(room - ceil(titleSize.width) - Self.gap, room * 0.3))
        let titleWidth = min(ceil(titleSize.width), max(0, room - (detailWidth > 0 ? detailWidth + Self.gap : 0)))
        title.frame = CGRect(x: x, y: (mid - titleSize.height / 2).rounded(), width: titleWidth, height: ceil(titleSize.height))
        detail.frame = CGRect(x: end - detailWidth, y: (mid - detailSize.height / 2).rounded(), width: detailWidth, height: ceil(detailSize.height))
    }

    override func accessibilityPerformPress() -> Bool {
        guard isSelectable else { return false }
        onPress()
        return true
    }
}

/// A column of rows (``HomeChiefPickerRow``): the pointer or the arrow keys move one highlight, and a click released
/// on a row, or Return on the highlighted one, picks it. It draws no surface of its own.
final class HomeChiefPickerRows: NSView {
    var metrics = HomeChiefPickerRowMetrics() {
        didSet {
            guard metrics != oldValue else { return }
            for view in views { view.metrics = metrics }
            needsLayout = true
        }
    }
    var onPick: (HomeChiefPickerRow) -> Void = { _ in }
    /// The pointer took the highlight: the layout's keyboard goes on from this column.
    var onPointer: () -> Void = {}
    /// The keyboard is in this column (``HomeChiefPickerZone``).
    var isKeyboardActive = false { didSet { if isKeyboardActive != oldValue { for view in views { view.isKeyboardActive = isKeyboardActive } } } }
    /// Whether any row can be picked.
    var hasChoices: Bool { views.contains(where: \.isSelectable) }
    private(set) var rows: [HomeChiefPickerRow] = []
    private(set) var views: [HomeChiefPickerRowView] = []
    private(set) var highlighted: String?
    private var pressed: String?
    private var ink = HomeChiefOnboardingInk.dark

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `rows`. The same rows in the same order keep their views, so a pick only moves the check mark.
    func setRows(_ rows: [HomeChiefPickerRow]) {
        if rows.map(\.id) == self.rows.map(\.id) {
            for (view, row) in zip(views, rows) { view.show(row) }
        } else {
            for view in views { view.removeFromSuperview() }
            views = rows.map { row in
                let view = HomeChiefPickerRowView(row: row, metrics: metrics)
                view.applyInk(ink)
                view.isKeyboardActive = isKeyboardActive
                view.isHighlighted = row.id == highlighted  // new views: the highlight is drawn again
                view.onPress = { [weak self, weak view] in
                    guard let self, let view else { return }
                    onPick(view.row)
                }
                addSubview(view)
                return view
            }
        }
        self.rows = rows
        if let highlighted, !views.contains(where: { $0.row.id == highlighted && $0.isSelectable }) { highlight(nil) }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        for view in views { view.applyInk(ink) }
    }

    /// The column's height with every row.
    var fittingHeight: CGFloat {
        views.reduce(2 * metrics.inset - (views.isEmpty ? 0 : metrics.gap)) {
            $0 + ($1.row.kind == .header ? metrics.headerHeight : metrics.rowHeight) + metrics.gap
        }
    }

    override func layout() {
        super.layout()
        var y = metrics.inset
        for view in views {
            let height = view.row.kind == .header ? metrics.headerHeight : metrics.rowHeight
            view.frame = CGRect(x: metrics.inset, y: y, width: max(0, bounds.width - 2 * metrics.inset), height: height)
            y += height + metrics.gap
        }
    }

    // MARK: Highlight

    func highlight(_ id: String?) {
        guard id != highlighted else { return }
        highlighted = id
        for view in views { view.isHighlighted = view.row.id == id }
    }

    /// Highlights the picked row, else the first one that can be picked.
    func highlightDefault() {
        let choices = views.filter(\.isSelectable)
        highlight((choices.first { $0.row.isOn } ?? choices.first)?.row.id)
    }

    /// Moves the highlight `delta` rows down (negative: up) among the rows that can be picked, stopping at the ends.
    func move(_ delta: Int) {
        let choices = views.filter(\.isSelectable)
        guard !choices.isEmpty else { return }
        guard let at = choices.firstIndex(where: { $0.row.id == highlighted }) else {
            highlight((delta < 0 ? choices.last : choices.first)?.row.id)
            return
        }
        highlight(choices[min(max(at + delta, 0), choices.count - 1)].row.id)
    }

    /// The highlighted row, nil for none.
    var highlightedRow: HomeChiefPickerRow? { views.first { $0.row.id == highlighted && $0.isSelectable }?.row }

    /// The highlighted row's frame, for a scroll view to keep in sight.
    var highlightedFrame: CGRect? { views.first { $0.row.id == highlighted }?.frame }

    /// Picks the highlighted row; false with none.
    @discardableResult
    func activate() -> Bool {
        guard let row = highlightedRow else { return false }
        onPick(row)
        return true
    }

    // MARK: Pointer

    private func view(at event: NSEvent) -> HomeChiefPickerRowView? {
        let point = convert(event.locationInWindow, from: nil)
        return views.first { $0.frame.contains(point) && $0.isSelectable }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    /// The pointer's highlight: a row under it takes the keyboard's place with it.
    private func point(at event: NSEvent) {
        let id = view(at: event)?.row.id
        highlight(id)
        if id != nil { onPointer() }
    }

    override func mouseMoved(with event: NSEvent) { point(at: event) }
    override func mouseEntered(with event: NSEvent) { point(at: event) }
    override func mouseExited(with event: NSEvent) { highlight(nil) }
    override func mouseDown(with event: NSEvent) {
        point(at: event)
        pressed = highlighted
    }
    override func mouseDragged(with event: NSEvent) { highlight(view(at: event)?.row.id) }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        // On release, on the row it went down on: dragging away cancels the click.
        guard let view = view(at: event), view.row.id == pressed else { return }
        onPick(view.row)
    }

    /// The column takes its rows' clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
