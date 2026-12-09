import AppKit
import CmuxNextDesign

/// A scrolling column of rows (``HomeChiefPickerRows``), with one line in its place when a search matches nothing.
final class HomeChiefPickerList: NSView {
    let rows = HomeChiefPickerRows()
    private let scrollView = NSScrollView()
    private let empty = ChromeLabel(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = rows
        addSubview(scrollView)
        empty.isSelectable = false
        empty.alignment = .center
        empty.maximumNumberOfLines = 2
        empty.font = .systemFont(ofSize: TypeScale.Base.detail)
        empty.isHidden = true
        addSubview(empty)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `rows`; with none, `emptyText` in their place.
    func setRows(_ rows: [HomeChiefPickerRow], emptyText: String? = nil) {
        self.rows.setRows(rows)
        empty.stringValue = emptyText ?? ""
        empty.isHidden = !rows.isEmpty || emptyText == nil
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        rows.applyInk(ink)
        empty.textColor = ink.secondary
    }

    /// Moves the highlight and keeps it in sight. Not animated: the keys repeat.
    func move(_ delta: Int) {
        rows.move(delta)
        reveal()
    }

    func reveal() {
        guard let frame = rows.highlightedFrame else { return }
        rows.scrollToVisible(frame.insetBy(dx: 0, dy: -rows.metrics.inset))
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let height = rows.fittingHeight
        let frame = CGRect(x: 0, y: 0, width: scrollView.contentSize.width, height: height)
        if rows.frame != frame { rows.frame = frame }
        let size = empty.size(forWidth: max(0, bounds.width - 32))
        empty.frame = CGRect(x: 16, y: 20, width: max(0, bounds.width - 32), height: ceil(size.height))
    }
}

/// The picker's search field: a borderless text field after a magnifier (or a harness's mark), in a quiet inset
/// capsule or bare, with no focus ring. The arrow keys, Tab, Return and Esc go to the picker (`onCommand`), which
/// keeps the keyboard in the field while its highlight moves: a letter typed at any time searches.
final class HomeChiefPickerSearchField: NSView, NSTextFieldDelegate {
    enum Command { case up, down, left, right, tab, backtab, enter, escape }

    var onChange: (String) -> Void = { _ in }
    /// True when the picker took the key.
    var onCommand: (Command) -> Bool = { _ in false }
    let field = NSTextField()
    private let glyph = NSImageView()
    private let mark = HomeChiefHarnessMark()
    private var ink = HomeChiefOnboardingInk.dark
    /// A harness whose mark leads the field in the magnifier's place (the pill's own mark, where the pill was).
    var leadingMark: String? {
        didSet {
            mark.harness = leadingMark
            mark.isHidden = leadingMark == nil
            glyph.isHidden = leadingMark != nil
            needsLayout = true
        }
    }
    /// Whether the field sits in its own inset shape; false leaves it bare on the surface.
    var drawsInset = true { didSet { paint() } }
    var cornerRadius: CGFloat = 8 { didSet { layer?.cornerRadius = cornerRadius } } // radius-allow: set by each layout, concentric with its surface
    var leadingPad: CGFloat = 10 { didSet { needsLayout = true } }
    var markSide: CGFloat = 15 { didSet { mark.side = markSide; needsLayout = true } }
    /// The Left and Right arrows go to the picker even with text in the field (the keyboard is in a group beside
    /// the list); false leaves them to the caret while there is text to move in.
    var arrowsLeaveText = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = cornerRadius
        glyph.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        glyph.imageScaling = .scaleProportionallyUpOrDown
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        mark.isHidden = true
        mark.side = markSide
        addSubview(mark)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.font = .systemFont(ofSize: TypeScale.Base.body)
        field.delegate = self
        field.setAccessibilityLabel(HomeChiefOnboardingStrings.search)
        addSubview(field)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    var stringValue: String {
        get { field.stringValue }
        set {
            guard field.stringValue != newValue else { return }
            field.stringValue = newValue
            // A seeded letter leaves the caret after it, as if it had been typed in the field.
            field.currentEditor()?.selectedRange = NSRange(location: (newValue as NSString).length, length: 0)
        }
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        paint()
    }

    private func paint() {
        layer?.backgroundColor = (drawsInset ? ink.insetStrong : .clear).cgColor
        glyph.contentTintColor = ink.secondary
        mark.applyInk(ink.text, dark: ink.isDark)
        field.textColor = ink.text
        field.placeholderAttributedString = NSAttributedString(string: HomeChiefOnboardingStrings.search, attributes: [
            .foregroundColor: ink.secondary, .font: field.font ?? NSFont.systemFont(ofSize: TypeScale.Base.body),
        ])
    }

    override func layout() {
        super.layout()
        let mid = bounds.height / 2
        let side = leadingMark == nil ? 14 : markSide
        let lead = CGRect(x: leadingPad, y: (mid - side / 2).rounded(), width: side, height: side)
        glyph.frame = lead
        mark.frame = lead
        let x = lead.maxX + 7
        let height = ceil(field.intrinsicContentSize.height)
        field.frame = CGRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: max(0, bounds.width - x - 10), height: height)
    }

    /// A click anywhere in the shape puts the caret in the field.
    override func mouseDown(with event: NSEvent) {
        _ = FocusRoute(.person, "Meet Chief: a click in the picker's search field").moveKeyboard(in: window, to: field)
    }

    func controlTextDidChange(_ obj: Notification) { onChange(field.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): return onCommand(.up)
        case #selector(NSResponder.moveDown(_:)): return onCommand(.down)
        case #selector(NSResponder.insertNewline(_:)): return onCommand(.enter)
        case #selector(NSResponder.cancelOperation(_:)): return onCommand(.escape)
        case #selector(NSResponder.insertTab(_:)): return onCommand(.tab)
        case #selector(NSResponder.insertBacktab(_:)): return onCommand(.backtab)
        // The caret keeps the arrows while there is text to move in and the keyboard is in the list.
        case #selector(NSResponder.moveLeft(_:)): return (field.stringValue.isEmpty || arrowsLeaveText) && onCommand(.left)
        case #selector(NSResponder.moveRight(_:)): return (field.stringValue.isEmpty || arrowsLeaveText) && onCommand(.right)
        default: return false
        }
    }
}

/// One group of a picker layout the keyboard can be in: a list of rows, a rail, a strip of segments, the dock's
/// buttons. The search field keeps the keyboard itself; the layout's keys (``HomeChiefPickerContentView/takeKey(_:)``)
/// move one highlight inside the group the keyboard is in, and from group to group. The highlight is a fill, never
/// a focus ring.
final class HomeChiefPickerZone {
    enum Axis { case vertical, horizontal }
    enum Direction: Hashable { case up, down, left, right }

    /// The way its choices run: the arrows along it move the highlight.
    let axis: Axis
    /// False while the group has nothing to pick (hidden, or every choice off): the keyboard passes over it.
    var isAvailable: () -> Bool = { true }
    /// The keyboard came (true) or left: shows or clears the group's highlight.
    var focus: (Bool) -> Void = { _ in }
    /// Moves the highlight along the axis; false at an end.
    var move: (Int) -> Bool = { _ in false }
    /// Return: picks the highlight; true when that pick closes the picker.
    var activate: () -> Bool = { false }
    /// Keeps the highlight in sight (a scrolling list), when a key moved the keyboard here.
    var reveal: () -> Void = {}
    /// The groups an arrow goes to from this one (their places in the layout's list), the first available one:
    /// an arrow across the axis, or along it from the group's end.
    var neighbors: [Direction: [Int]] = [:]

    init(axis: Axis) {
        self.axis = axis
    }

    /// A group that is a column of rows. `follows`: the highlight picks as it moves, as a sidebar's selection does
    /// (a harness rail). `closes`: Return on a row ends the picker (a model). `reveal` keeps the highlight in sight
    /// in a scrolling list.
    static func rows(_ rows: HomeChiefPickerRows, follows: Bool = false, closes: Bool = false,
                     reveal: @escaping () -> Void = {}) -> HomeChiefPickerZone {
        let zone = HomeChiefPickerZone(axis: .vertical)
        zone.isAvailable = { [weak rows] in rows.map { !$0.isHidden && $0.hasChoices } ?? false }
        zone.focus = { [weak rows] on in
            guard let rows else { return }
            rows.isKeyboardActive = on
            if !on { return rows.highlight(nil) }
            if rows.highlightedRow == nil { rows.highlightDefault() }
        }
        zone.reveal = reveal
        zone.move = { [weak rows] delta in
            guard let rows else { return false }
            let before = rows.highlighted
            rows.move(delta)
            reveal()
            guard rows.highlighted != before else { return false }
            if follows { rows.activate() }
            return true
        }
        zone.activate = { [weak rows] in (rows?.activate() ?? false) && closes }
        return zone
    }

    /// A group that is a strip of segments: Left and Right move a cursor, Return picks the segment under it.
    static func segments(_ segments: HomeChiefOnboardingSegments) -> HomeChiefPickerZone {
        let zone = HomeChiefPickerZone(axis: .horizontal)
        zone.isAvailable = { [weak segments] in segments.map { !$0.isHidden && $0.isEnabled && !$0.values.isEmpty } ?? false }
        zone.focus = { [weak segments] on in segments?.cursor = on ? (segments?.selected ?? segments?.values.first) : nil }
        zone.move = { [weak segments] delta in segments?.moveCursor(delta) ?? false }
        zone.activate = { [weak segments] in
            segments?.pickCursor()
            return false
        }
        return zone
    }
}

/// What the four picker layouts share (``HomeChiefPickerStyle``): the picker's values, its ink, the callbacks to
/// the controller, hairlines and captions, and the keyboard's place among the layout's groups
/// (``HomeChiefPickerZone``). A layout draws no surface: the controller's glass is under it.
class HomeChiefPickerContentView: NSView, ReduceTransparencyFollower {
    /// A pick: the host runs it on the Chief's engine or the settings.
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// The layout's ``preferredSize`` changed; true animates the panel to it.
    var onResize: (Bool) -> Void = { _ in }
    private(set) var context: HomeChiefPickerContext
    private(set) var ink: HomeChiefOnboardingInk
    private var hairlines: [NSView] = []
    private var captions: [ChromeLabel] = []
    /// "More Settings…", quiet at the base of every layout: Settings > Chief, where every Chief setting is. A layout
    /// adds it over its own views and places it.
    let more = HomeChiefOnboardingButton(style: .link, title: HomeChiefOnboardingStrings.moreSettings)
    /// The layout's groups, in the order Tab goes through them.
    private var zones: [HomeChiefPickerZone] = []
    /// The group the keyboard is in.
    private(set) var activeZone = 0
    /// The group the keyboard starts in, and comes back to when the search text changes: the model list.
    private var primaryZone = 0
    /// The layout's search field: its arrows go to the picker while the keyboard is in another group.
    private weak var zoneSearch: HomeChiefPickerSearchField?

    init(context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk) {
        self.context = context
        self.ink = ink
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeChiefOnboardingStrings.model)
        // The search field keeps the keys: a cursor shows on the link when the keyboard is there.
        more.takesKeyboard = false
        more.onClick = { [weak self] in self?.openMore() }
        ReduceTransparency.shared.register(following: self)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The layout paints its opaque card whatever the glass under it: a DEV stage fixed to light or dark, whose ink
    /// the theme's glass was not measured for. Read at the next ``refresh()``.
    var isSolid = false
    /// The surface's corner radius; every shape inside is concentric with it.
    var cornerRadius: CGFloat { 16 }
    /// The panel's size for what the layout shows now.
    var preferredSize: NSSize { NSSize(width: 320, height: 240) }
    /// The view that takes the keyboard when the panel opens.
    var initialResponder: NSView? { nil }

    /// Takes new values (a pick answered, the check answered) or a new ink (the stage changed).
    final func apply(_ context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk) {
        self.context = context
        self.ink = ink
        refresh()
    }

    /// Builds the layout's rows from ``context`` and paints it in ``ink``. Layouts call `super` first.
    func refresh() {
        layer?.cornerRadius = cornerRadius // radius-allow: the picker's surface radius, set by each layout
        // Reduce Transparency, or a look fixed whatever the theme: an opaque card under the content, in the ink's own
        // look, where the glass would be.
        layer?.backgroundColor = (ReduceTransparency.shared.isEnabled || isSolid ? ink.card : .clear).cgColor
        for line in hairlines { line.layer?.backgroundColor = ink.separator.cgColor }
        for caption in captions { caption.textColor = ink.secondary }
        more.applyInk(.init(text: ink.secondary, hoverText: ink.text, hoverFill: ink.hover, pressedFill: ink.selection))
        needsLayout = true
    }

    func reduceTransparencyChanged() { refresh() }

    /// "More Settings…": the host opens Settings > Chief, and the picker closes.
    func openMore() {
        onAction(.moreSettings)
        onClose()
    }

    /// The keyboard's group for "More Settings…": Return opens it.
    func makeMoreZone() -> HomeChiefPickerZone {
        let zone = HomeChiefPickerZone(axis: .horizontal)
        zone.focus = { [weak self] on in self?.more.showsFocus = on }
        zone.activate = { [weak self] in
            self?.onAction(.moreSettings)
            return true
        }
        return zone
    }

    /// Places "More Settings…" against the trailing edge `trailing`, centred on `midY`; returns its leading edge.
    @discardableResult
    func placeMore(trailing: CGFloat, midY: CGFloat) -> CGFloat {
        let width = more.fittingWidth
        more.frame = CGRect(x: trailing - width, y: (midY - more.height / 2).rounded(), width: width, height: more.height)
        return more.frame.minX
    }

    // MARK: The keyboard

    /// The layout's groups, in Tab's order; the keyboard starts in `primary` (the model list).
    func setZones(_ zones: [HomeChiefPickerZone], primary: Int, search: HomeChiefPickerSearchField?) {
        self.zones = zones
        primaryZone = primary
        activeZone = primary
        zoneSearch = search
    }

    /// Puts the keyboard in the group at `index`: the highlight leaves the one it was in.
    func activateZone(_ index: Int) {
        guard zones.indices.contains(index) else { return }
        if index != activeZone {
            zones[activeZone].focus(false)
            activeZone = index
        }
        zones[index].focus(true)
        zones[index].reveal()
        zoneSearch?.arrowsLeaveText = index != primaryZone
    }

    /// Back to the model list (the search text changed, or a rail's harness was taken).
    func activatePrimaryZone() { activateZone(primaryZone) }

    /// The pointer took the highlight of the group at `index`: the keyboard goes on from there.
    func pointerTookZone(_ index: Int) {
        guard index != activeZone, zones.indices.contains(index) else { return }
        zones[activeZone].focus(false)
        activeZone = index
        zones[index].focus(true)
        zoneSearch?.arrowsLeaveText = index != primaryZone
    }

    /// Shows the highlight of the group the keyboard is in again (its rows were rebuilt).
    func keepHighlight() {
        guard zones.indices.contains(activeZone) else { return }
        if zones[activeZone].isAvailable() { zones[activeZone].focus(true) } else { activatePrimaryZone() }
    }

    /// The next available group `delta` places on in Tab's order, around the ends.
    private func cycleZone(_ delta: Int) {
        guard !zones.isEmpty else { return }
        var index = activeZone
        for _ in zones.indices {
            index = ((index + delta) % zones.count + zones.count) % zones.count
            if zones[index].isAvailable() { return activateZone(index) }
        }
    }

    /// The group an arrow goes to from the one the keyboard is in, when it names one that is available.
    private func crossZone(_ direction: HomeChiefPickerZone.Direction) {
        guard zones.indices.contains(activeZone),
              let next = zones[activeZone].neighbors[direction]?.first(where: { zones.indices.contains($0) && zones[$0].isAvailable() }) else { return }
        activateZone(next)
    }

    /// The picker's keys, from the search field (which keeps the keyboard): the arrows along a group's axis move
    /// its highlight, the others cross to the group beside it; Tab and Shift-Tab go through every group; Return
    /// picks; Esc closes. Never animated: the keys repeat.
    @discardableResult
    func takeKey(_ command: HomeChiefPickerSearchField.Command) -> Bool {
        guard zones.indices.contains(activeZone) else {
            if command == .escape { onClose() }
            return command == .escape
        }
        let zone = zones[activeZone]
        switch command {
        case .tab: cycleZone(1)
        case .backtab: cycleZone(-1)
        case .up, .down:
            let direction: HomeChiefPickerZone.Direction = command == .up ? .up : .down
            if zone.axis != .vertical || !zone.move(command == .up ? -1 : 1) { crossZone(direction) }
        case .left, .right:
            let direction: HomeChiefPickerZone.Direction = command == .left ? .left : .right
            if zone.axis != .horizontal || !zone.move(command == .left ? -1 : 1) { crossZone(direction) }
        case .enter: if zone.activate() { onClose() }
        case .escape: onClose()
        }
        return true
    }

    /// Runs a row's action; a row the layout handles itself has none.
    func pick(_ row: HomeChiefPickerRow) {
        guard row.isEnabled, let action = row.action else { return }
        onAction(action)
    }

    /// One device pixel.
    var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    /// A hairline; the layout hands it over with ``adopt(hairlines:captions:)`` and places it.
    static func makeHairline() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        return line
    }

    /// A small label over a group of rows ("Reasoning").
    static func makeCaption(_ text: String) -> ChromeLabel {
        let label = ChromeLabel(labelWithString: text)
        label.isSelectable = false
        label.font = .systemFont(ofSize: TypeScale.Base.caption, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    /// One line of secondary text that shortens in the middle (the account and endpoint).
    static func makeReceipt() -> ChromeLabel {
        let label = ChromeLabel(labelWithString: "")
        label.isSelectable = false
        label.font = .systemFont(ofSize: TypeScale.Base.caption)
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }

    /// Secondary text that wraps (a permission mode's line).
    static func makeNote(_ text: String = "") -> ChromeLabel {
        let label = ChromeLabel(wrappingLabelWithString: text)
        label.isSelectable = false
        label.font = .systemFont(ofSize: TypeScale.Base.caption)
        label.maximumNumberOfLines = 3
        return label
    }

    /// Takes the layout's hairlines and its secondary labels: adds them, and paints them with every ``refresh()``.
    func adopt(hairlines lines: [NSView] = [], captions labels: [ChromeLabel] = []) {
        for line in lines { addSubview(line) }
        for label in labels { addSubview(label) }
        hairlines += lines
        captions += labels
    }

    /// Places a one-line label at `x`, `y`, `width` wide; returns its bottom edge.
    @discardableResult
    func place(_ label: ChromeLabel, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let height = ceil(label.naturalSize.height)
        label.frame = CGRect(x: x, y: y, width: max(0, width), height: height)
        return y + height
    }
}
