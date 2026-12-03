public import AppKit
public import CmuxNextDesignTokens

/// A smart field in a cmux dialog card (``CmuxDialogField/suggest(_:)``): one field, the rows it can take filtered as
/// the person types, a status line under it (checking, ready, why not) and an inline name at that line's end. Up and
/// Down move through the rows, Return or a click puts the row's value in the field (Leo, 2026-11-23: "get more
/// creative with these lifeless-ass fucking menus").
///
/// The host keeps it current in place (``setRows(_:)``, ``setStatus(_:)``, ``setNamePlaceholder(_:)``): a redraw of the
/// card would take the caret from the person typing.
@MainActor
public final class CmuxDialogSuggestView: NSStackView {
    public let field: ThemedTextField
    public let nameField: ThemedTextField?
    private(set) var rows: [CmuxDialogSuggestion]
    private(set) var shown: [CmuxDialogSuggestion] = []
    /// The row Up and Down moved to; nil while none is.
    private(set) var highlighted: Int?
    private let list = NSStackView()
    private let scroll = OverlayScrollView()
    private var scrollHeight: NSLayoutConstraint?
    private let statusGlyph = StatusIndicatorView(frame: .zero)
    private let statusText = ThemedLabel(labelWithString: "")
    private let statusLine = NSStackView()
    private let width: CGFloat
    private let visibleRows: Int
    /// Called after the person picked a row (its value is in the field by then).
    var onPick: ((CmuxDialogSuggestion) -> Void)?

    static var rowHeight: CGFloat { 28 * Typography.userScale }
    static var fieldHeight: CGFloat { 30 * Typography.userScale }

    init(_ suggest: CmuxDialogSuggest, width: CGFloat) {
        self.width = width
        rows = suggest.rows
        visibleRows = max(suggest.visibleRows, 1)
        field = ThemedTextField(string: suggest.initial)
        nameField = suggest.nameID.map { _ in ThemedTextField(string: suggest.nameInitial) }
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = Metrics.space2
        translatesAutoresizingMaskIntoConstraints = false

        field.font = .systemFont(ofSize: Typography.cardMessage.pointSize + 2)
        field.placeholderString = suggest.placeholder
        field.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.field.\(suggest.id)")
        field.setAccessibilityLabel(suggest.placeholder)
        let box = ThemedFieldBox(field: field, height: Self.fieldHeight)
        box.widthAnchor.constraint(equalToConstant: width).isActive = true
        addArrangedSubview(box)

        buildStatusLine(suggest)
        addArrangedSubview(statusLine)

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.list)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = list
        let height = scroll.heightAnchor.constraint(equalToConstant: 0)
        scrollHeight = height
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.widthAnchor.constraint(equalToConstant: width),
            scroll.widthAnchor.constraint(equalToConstant: width),
            height,
        ])
        addArrangedSubview(scroll)
        setStatus(suggest.status)
        filter(refit: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    /// The status glyph and words, then the inline name at the line's end.
    private func buildStatusLine(_ suggest: CmuxDialogSuggest) {
        statusLine.orientation = .horizontal
        statusLine.alignment = .centerY
        statusLine.spacing = Metrics.space2
        statusLine.translatesAutoresizingMaskIntoConstraints = false
        statusLine.widthAnchor.constraint(equalToConstant: width).isActive = true
        let side = Typography.cardBody.pointSize
        statusGlyph.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([statusGlyph.widthAnchor.constraint(equalToConstant: side), statusGlyph.heightAnchor.constraint(equalToConstant: side)])
        statusText.font = Typography.cardBody
        statusText.ink = .secondary
        statusText.lineBreakMode = .byTruncatingTail
        statusText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusText.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.suggest.status")
        statusLine.addArrangedSubview(statusGlyph)
        statusLine.addArrangedSubview(statusText)
        statusLine.addArrangedSubview(NSView())
        guard let nameField else { return }
        let caption = ThemedLabel(labelWithString: suggest.nameCaption)
        caption.font = Typography.cardBody
        caption.ink = .tertiary
        nameField.font = Typography.cardBody
        nameField.placeholderString = suggest.namePlaceholder
        nameField.alignment = .right
        nameField.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.field.\(suggest.nameID ?? "name")")
        nameField.setAccessibilityLabel(suggest.nameCaption)
        // Inline: no box until it takes the keyboard, so the name reads as part of the line it sits on.
        let box = ThemedFieldBox(field: nameField, height: Self.rowHeight - Metrics.space2)
        box.widthAnchor.constraint(equalToConstant: min(150 * Typography.userScale, width / 2)).isActive = true
        statusLine.addArrangedSubview(caption)
        statusLine.addArrangedSubview(box)
    }

    // MARK: From the host

    /// Lists `rows` (the tailnet's machines arrived, or their ssh probe), keeping the field's text and caret.
    public func setRows(_ rows: [CmuxDialogSuggestion]) {
        guard rows != self.rows else { return }
        self.rows = rows
        filter()
    }

    /// What the field's text found; nil hides the line's glyph and words.
    public func setStatus(_ status: CmuxDialogStatus?) {
        statusText.stringValue = status?.text ?? ""
        statusText.themedToolTip = status?.help
        statusGlyph.isHidden = status == nil
        switch status?.state {
        case .checking?: statusGlyph.configure(.busy)
        case .ready?: statusGlyph.configure(.success)
        case .failed?: statusGlyph.configure(.error)
        case nil: statusGlyph.configure(.idle)
        }
        statusText.ink = status?.state == .failed ? .danger : .secondary
        statusText.setAccessibilityLabel(status?.text)
    }

    /// What the name is when the person types none.
    public func setNamePlaceholder(_ text: String) {
        guard let nameField, nameField.placeholderString != text else { return }
        nameField.placeholderString = text
    }

    // MARK: Rows

    /// Shows the rows that match the field's text; the highlight stays on the row it was on when that row still shows.
    func filter(refit: Bool = true) {
        let keep = highlighted.flatMap { shown.indices.contains($0) ? shown[$0].id : nil }
        let text = field.stringValue
        // The row the field already holds is the answer, not a suggestion: the rest stay as other choices.
        shown = rows.filter { $0.matches(text) || text == $0.value }
        highlighted = keep.flatMap { id in shown.firstIndex { $0.id == id } }
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, row) in shown.enumerated() {
            let view = CmuxDialogSuggestRow(row, width: width, picked: row.value == text) { [weak self] in self?.pick(index) }
            list.addArrangedSubview(view)
        }
        paintHighlight()
        scrollHeight?.constant = CGFloat(min(shown.count, visibleRows)) * Self.rowHeight
        scroll.isHidden = shown.isEmpty
        if refit { (window as? CmuxFloatingDialogPanel)?.refit() }
    }

    /// Up (`by` -1) or Down (+1) through the enabled rows; true when there was a row to move to.
    func move(by step: Int) -> Bool {
        let enabled = shown.indices.filter { shown[$0].isEnabled }
        guard !enabled.isEmpty else { return false }
        let at = highlighted.flatMap { enabled.firstIndex(of: $0) }
        let next = at.map { min(max($0 + step, 0), enabled.count - 1) } ?? (step > 0 ? 0 : enabled.count - 1)
        highlighted = enabled[next]
        paintHighlight()
        let views = list.arrangedSubviews
        if views.indices.contains(enabled[next]) { views[enabled[next]].scrollToVisible(views[enabled[next]].bounds) }
        return true
    }

    /// Return: picks the highlighted row when the field does not hold it yet; false lets Return press the default button.
    func pickHighlighted() -> Bool {
        guard let highlighted, shown.indices.contains(highlighted), shown[highlighted].value != field.stringValue else { return false }
        pick(highlighted)
        return true
    }

    private func pick(_ index: Int) {
        guard shown.indices.contains(index), shown[index].isEnabled else { return }
        let row = shown[index]
        field.stringValue = row.value
        highlighted = nil
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: (row.value as NSString).length, length: 0)
        filter()
        onPick?(row)
    }

    private func paintHighlight() {
        for (index, view) in list.arrangedSubviews.enumerated() {
            (view as? CmuxDialogSuggestRow)?.isHighlighted = index == highlighted
        }
    }
}

/// One row under a smart field: the online dot, the machine's symbol, its name and a quiet detail, a trailing badge.
/// A control, so a press on it picks it (and the floating panel never reads the press as a drag).
@MainActor
final class CmuxDialogSuggestRow: NSControl {
    let row: CmuxDialogSuggestion
    private let onPick: () -> Void
    private var hovering = false
    var isHighlighted = false { didSet { if oldValue != isHighlighted { needsDisplay = true } } }

    init(_ row: CmuxDialogSuggestion, width: CGFloat, picked: Bool, onPick: @escaping () -> Void) {
        self.row = row
        self.onPick = onPick
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let font = Typography.cardMessage
        let dot = DotView(online: row.online)
        let symbol = ThemedImageView(image: NSImage.systemSymbol(row.symbol, accessibilityDescription: nil) ?? NSImage())
        symbol.symbolConfiguration = .init(pointSize: font.pointSize, weight: .regular)
        symbol.ink = .secondary
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.widthAnchor.constraint(equalToConstant: font.pointSize + 4).isActive = true
        let title = ThemedLabel(labelWithString: row.title)
        title.font = picked ? .systemFont(ofSize: font.pointSize, weight: .semibold) : font
        title.ink = .primary
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detail = ThemedLabel(labelWithString: row.detail)
        detail.font = Typography.cardBody
        detail.ink = .tertiary
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        let views: [NSView] = [dot, symbol, title, detail, NSView()] + (row.badge.map { badge in
            let label = ThemedLabel(labelWithString: badge)
            label.font = Typography.cardBody
            label.ink = .tertiary
            return [label]
        } ?? [])
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Metrics.space2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: Metrics.space2, bottom: 0, right: Metrics.space2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: CmuxDialogSuggestView.rowHeight),
        ])
        alphaValue = row.isEnabled ? 1 : 0.45
        isEnabled = row.isEnabled
        identifier = NSUserInterfaceItemIdentifier("cmux.dialog.suggest.row.\(row.id)")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel([row.title, row.detail, row.badge ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func updateLayer() {
        performWithTheme {
            layer?.cornerRadius = Metrics.itemCornerRadius
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = isHighlighted ? Palette.selectionFill.cgColor
                : hovering && isEnabled ? Palette.hoverFill.cgColor : NSColor.clear.cgColor
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onPick()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPick()
        return true
    }
}

/// The online dot: filled in the success ink when online, a hollow ring when not, nothing when unknown.
@MainActor
private final class DotView: NSView {
    private let online: Bool?
    private static var side: CGFloat { 7 * Typography.userScale }

    init(online: Bool?) {
        self.online = online
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        widthAnchor.constraint(equalToConstant: Self.side).isActive = true
        heightAnchor.constraint(equalToConstant: Self.side).isActive = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        performWithTheme {
            layer?.cornerRadius = Self.side / 2
            switch online {
            case true?:
                layer?.backgroundColor = Palette.success.cgColor
                layer?.borderWidth = 0
            case false?:
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderColor = Palette.textTertiary.cgColor
                layer?.borderWidth = 1
            case nil:
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
            }
        }
    }
}
