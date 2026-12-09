import AppKit
import CmuxNextDesign

/// Layout 2, the native menu with a dock. It reads as a menu: a search line, then one flat list of 28 point rows
/// with every model under its harness's header, where a click or Return picks and closes. Along the bottom a dock,
/// inset from the surface and concentric with it, holds the levers that do not close the menu: Effort and
/// Permissions as menu buttons, then the account and endpoint, all on one line.
///
/// Keys (the search field keeps the keyboard, so a letter searches at any time): Up and Down move in the list and
/// Return picks; Down from the last row, or Tab, goes to the dock, where Left and Right choose a lever and Return
/// opens its menu; Up comes back; Esc closes.
final class HomeChiefPickerMenu: HomeChiefPickerContentView {
    private let search = HomeChiefPickerSearchField()
    private let list = HomeChiefPickerList()
    private let dock = NSView()
    private let effort = HomeChiefPickerMenuButton(caption: HomeChiefOnboardingStrings.effort)
    private let mode = HomeChiefPickerMenuButton(caption: HomeChiefOnboardingStrings.permissions)
    private let receipt = HomeChiefPickerContentView.makeReceipt()
    private let searchLine = HomeChiefPickerContentView.makeHairline()
    private var query = ""
    /// The dock's lever the keyboard is on.
    private var dockCursor: HomeChiefPickerMenuButton?
    /// The list's height, fixed when the menu opens: a search shortens the list, never the menu.
    private let listHeight: CGFloat

    private static let width: CGFloat = 384
    private static let radius: CGFloat = 13
    /// The dock's and the rows' inset from the surface; the surface's radius less it is theirs (8).
    private static let inset: CGFloat = 5
    private static let searchHeight: CGFloat = 36
    private static let dockHeight: CGFloat = 34
    private static let metrics = HomeChiefPickerRowMetrics(rowHeight: 28, headerHeight: 26, inset: inset, pad: 8, radius: radius - inset)
    /// The most rows the list shows before it scrolls.
    private static let mostRows: CGFloat = 9.5

    override init(context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk) {
        let rows = context.groupedRows()
        let fitting = rows.reduce(2 * Self.inset) { $0 + ($1.kind == .header ? Self.metrics.headerHeight : Self.metrics.rowHeight) }
        listHeight = min(max(fitting, 3 * Self.metrics.rowHeight), Self.mostRows * Self.metrics.rowHeight)
        super.init(context: context, ink: ink)
        search.drawsInset = false
        search.leadingPad = 13
        addSubview(search)
        list.rows.metrics = Self.metrics
        addSubview(list)
        dock.wantsLayer = true
        dock.layer?.cornerCurve = .continuous
        dock.layer?.cornerRadius = Self.radius - Self.inset // radius-allow: concentric with the menu's surface
        addSubview(dock)
        adopt(hairlines: [searchLine], captions: [receipt])
        for view in [effort, mode, receipt] as [NSView] { dock.addSubview(view) }
        addSubview(more)
        list.rows.onPick = { [weak self] row in
            guard let self else { return }
            pick(row)
            // A menu: a pick closes it.
            if row.isEnabled { onClose() }
        }
        effort.onPick = { [weak self] row in self?.pick(row) }
        mode.onPick = { [weak self] row in self?.pick(row) }
        search.onChange = { [weak self] text in
            guard let self else { return }
            query = text.trimmingCharacters(in: .whitespaces)
            refresh()
            activatePrimaryZone()
            list.rows.highlightDefault()
            list.reveal()
        }
        search.onCommand = { [weak self] command in self?.takeKey(command) ?? false }

        // The keyboard's groups: the list (where it starts; its own pick closes the menu), then the dock.
        let listZone = HomeChiefPickerZone.rows(list.rows, reveal: { [weak list] in list?.reveal() })
        listZone.neighbors = [.down: [1]]
        let dockZone = HomeChiefPickerZone(axis: .horizontal)
        dockZone.isAvailable = { [weak self] in self?.levers.contains(where: \.isLive) ?? false }
        dockZone.focus = { [weak self] on in
            guard let self else { return }
            if on, dockCursor?.isLive != true { dockCursor = levers.first(where: \.isLive) }
            for lever in levers { lever.showsFocus = on && lever === dockCursor }
        }
        dockZone.move = { [weak self] delta in
            guard let self else { return false }
            let live = levers.filter(\.isLive)
            guard let at = live.firstIndex(where: { $0 === self.dockCursor }), at + delta >= 0,
                  let next = live.dropFirst(at + delta).first else { return false }
            dockCursor = next
            for lever in levers { lever.showsFocus = lever === next }
            return true
        }
        dockZone.activate = { [weak self] in
            self?.dockCursor?.openMenu()
            return false
        }
        dockZone.neighbors = [.up: [0], .right: [2]]
        let moreZone = makeMoreZone()
        moreZone.neighbors = [.up: [0], .left: [1]]
        setZones([listZone, dockZone, moreZone], primary: 0, search: search)
        list.rows.onPointer = { [weak self] in self?.pointerTookZone(0) }
    }

    /// The dock's levers, in order.
    private var levers: [HomeChiefPickerMenuButton] { [effort, mode] }

    required init?(coder: NSCoder) { nil }

    override var cornerRadius: CGFloat { Self.radius }
    override var preferredSize: NSSize {
        NSSize(width: Self.width, height: Self.searchHeight + 1 + listHeight + Self.dockHeight + 2 * Self.inset)
    }
    override var initialResponder: NSView? { search.field }

    override func refresh() {
        super.refresh()
        search.applyInk(ink)
        list.setRows(context.groupedRows(query: query), emptyText: query.isEmpty ? nil : HomeChiefOnboardingStrings.noMatch(query))
        list.applyInk(ink)
        dock.layer?.backgroundColor = ink.inset.cgColor
        dock.layer?.borderColor = ink.separator.cgColor
        dock.layer?.borderWidth = hairline
        effort.show(context.effortRows, placeholder: HomeChiefOnboardingStrings.effort)
        effort.applyInk(ink)
        mode.show(context.modeRows, placeholder: HomeChiefOnboardingStrings.permissions)
        mode.applyInk(ink)
        receipt.stringValue = context.receipt(context.harness)
        keepHighlight()
    }

    override func layout() {
        super.layout()
        let width = bounds.width, line = hairline
        search.frame = CGRect(x: 0, y: 0, width: width, height: Self.searchHeight)
        searchLine.frame = CGRect(x: 0, y: Self.searchHeight, width: width, height: line)
        let dockTop = bounds.height - Self.inset - Self.dockHeight
        list.frame = CGRect(x: 0, y: Self.searchHeight + line, width: width, height: max(0, dockTop - Self.searchHeight - line))
        dock.frame = CGRect(x: Self.inset, y: dockTop, width: width - 2 * Self.inset, height: Self.dockHeight)
        // The dock's buttons sit 3 points in: their radius is the dock's less that.
        var x: CGFloat = 3
        for button in [effort, mode] {
            button.frame = CGRect(x: x, y: 3, width: button.fittingWidth, height: Self.dockHeight - 6)
            x = button.frame.maxX + 2
        }
        let height = ceil(receipt.naturalSize.height)
        // "More Settings…" at the dock's end, in the dock's own inset.
        let moreX = placeMore(trailing: dock.frame.maxX - 4, midY: dock.frame.midY) - dock.frame.minX
        receipt.frame = CGRect(x: x + 8, y: ((Self.dockHeight - height) / 2 + 0.5).rounded(), width: max(0, moreX - x - 8 - 8), height: height)
    }
}

/// A lever in the menu's dock: its picked value and a small double chevron; a press opens a native menu of its
/// choices with a check on the picked one. The menu opens on the press, as every pop-up button on the Mac does.
final class HomeChiefPickerMenuButton: NSView {
    var onPick: (HomeChiefPickerRow) -> Void = { _ in }
    /// Text before the picked value ("Simulate: ").
    var prefix = ""
    private let caption: String
    private var rows: [HomeChiefPickerRow] = []
    private let title = ChromeLabel(labelWithString: "")
    private let chevron = NSImageView()
    private var ink = HomeChiefOnboardingInk.dark
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    /// The keyboard is on it (the dock's cursor): it takes the selection's fill, never a focus ring.
    var showsFocus = false { didSet { if showsFocus != oldValue { paint() } } }
    /// Whether it has a choice to offer.
    var isLive: Bool { rows.contains { $0.isEnabled } }

    /// - Parameter caption: The lever's name: the menu's header and VoiceOver's label.
    init(caption: String) {
        self.caption = caption
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = 5 // radius-allow: concentric with the dock (8), 3 points in
        title.isSelectable = false
        title.font = .systemFont(ofSize: TypeScale.Base.detail)
        title.setAccessibilityElement(false)
        addSubview(title)
        chevron.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        chevron.setAccessibilityElement(false)
        addSubview(chevron)
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel(caption)
        toolTip = caption
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The lever's choices; with none, `placeholder` shows dimmed.
    func show(_ rows: [HomeChiefPickerRow], placeholder: String) {
        self.rows = rows
        title.stringValue = prefix + (rows.first { $0.isOn }?.title ?? placeholder)
        setAccessibilityValue(title.stringValue)
        alphaValue = isLive ? 1 : 0.45
        superview?.needsLayout = true
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        paint()
    }

    private func paint() {
        let fill: NSColor = !isLive ? .clear : showsFocus ? ink.selection : isHovered ? ink.hover : .clear
        layer?.backgroundColor = fill.cgColor
        title.textColor = ink.text
        chevron.contentTintColor = ink.secondary
    }

    var fittingWidth: CGFloat { ceil(title.naturalSize.width) + 8 + 4 + 9 + 7 }

    override func layout() {
        super.layout()
        let size = title.naturalSize
        title.frame = CGRect(x: 8, y: ((bounds.height - size.height) / 2).rounded(), width: ceil(size.width), height: ceil(size.height))
        chevron.frame = CGRect(x: title.frame.maxX + 4, y: ((bounds.height - 11) / 2).rounded(), width: 9, height: 11)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { openMenu() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    /// Opens the lever's menu, on the picked choice. The menu takes the arrows, Return and Esc itself.
    func openMenu() {
        guard isLive else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.appearance = effectiveAppearance
        menu.addItem(.sectionHeader(title: caption))
        var picked: NSMenuItem?
        for row in rows {
            let item = NSMenuItem(title: row.title, action: #selector(chose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = row.id
            item.state = row.isOn ? .on : .off
            item.isEnabled = row.isEnabled
            if row.isOn { picked = item }
            menu.addItem(item)
        }
        menu.popUp(positioning: picked, at: CGPoint(x: 0, y: bounds.height / 2), in: self)
        isHovered = false
    }

    @objc private func chose(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let row = rows.first(where: { $0.id == id }) else { return }
        onPick(row)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isLive else { return false }
        openMenu()
        return true
    }
}
