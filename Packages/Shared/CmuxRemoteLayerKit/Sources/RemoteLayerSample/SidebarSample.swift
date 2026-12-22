import AppKit
import CmuxRemoteLayerKit

// The sidebar sample: what the sample draws in a surface cmux opens as a window's left sidebar (`--cmux-sidebar
// --cmux-window ID`; one process serves every window). It fills the region cmux gives a sidebar helper, from the band that holds
// the Chief entry down to the last workspace row, at any width from 160 to 360 points: a Chief row, then workspace
// rows with a status mark, a title and an unread count. Hover is drawn in the rows (a helper has no tooltips yet), up,
// down and Return work once a click gave it the keyboard, and a right click opens a menu.
//
// Its rows are cmux's own while it has access (`helper.cmux`, SidebarLiveData.swift), and made-up ones until then
// (SidebarData.swift). It paints no background: cmux's own sidebar has none either, and what cmux draws behind the
// sidebar shows through.
//
// It draws its first frame with no work at all, and nothing here waits on the main thread: cmux shows its own sidebar
// while a sidebar helper is starting, not responding, crashed, quit or blocked.

/// Makes the surface of one window's sidebar.
enum SidebarSample {
    @MainActor
    static func surface(options: SampleArguments, cmux: RemoteLayerCmux, access: SampleAccessFollowers) -> RemoteLayerSurface {
        let data = CmuxSidebarData(window: options.window)
        let view = SidebarSampleView(frame: NSRect(x: 0, y: 0, width: 240, height: 480), data: data,
                                     testControls: options.sidebarTestControls)
        let surface = RemoteLayerSurface(view: view)
        surface.onTheme = { [weak view] in view?.apply($0) }
        surface.onFocus = { [weak view] in view?.paneFocused($0) }
        view.onContent = { [weak surface] in surface?.contentDidChange() }
        data.attach(cmux)
        access.add { [weak data] in
            data?.accessChanged()
            return data != nil
        }
        return surface
    }
}

/// The sidebar sample's root: the scrolling list, and under it Crash, Hang and Quit when `--sidebar-test-controls` asks for them.
final class SidebarSampleView: NSView {
    /// The rows changed without input (the data did), so cmux's copy of the accessibility tree follows.
    var onContent: (() -> Void)?
    private let scroll = NSScrollView()
    private let list: SidebarListView
    let data: any SidebarDataSource
    private var controls: [NSButton] = []
    private let misbehavior = SampleMisbehavior()

    init(frame: NSRect, data: any SidebarDataSource, testControls: Bool) {
        self.data = data
        list = SidebarListView(data: data)
        super.init(frame: frame)
        wantsLayer = true
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        addSubview(scroll)
        if testControls {
            controls = [("Crash", #selector(crashNow)), ("Hang", #selector(hangNow)), ("Quit", #selector(quitNow))].map { title, action in
                let button = NSButton(title: title, target: self, action: action)
                button.controlSize = .small
                button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                addSubview(button)
                return button
            }
        }
        data.onChange = { [weak self] in
            self?.list.reload()
            self?.onContent?()
        }
        apply(SidebarPalette())
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// The list takes all of the view; with test controls, all but a row of three at the bottom. Nothing has a minimum
    /// width: at 160 points the three buttons are about 45 points each.
    override func layout() {
        super.layout()
        var listHeight = bounds.height
        if !controls.isEmpty {
            let row: CGFloat = 22, pad: CGFloat = 8, gap: CGFloat = 4
            listHeight = max(bounds.height - row - pad * 2, 0)
            let each = max((bounds.width - pad * 2 - gap * 2) / 3, 0)
            for (index, button) in controls.enumerated() {
                button.frame = NSRect(x: pad + (each + gap) * CGFloat(index), y: listHeight + pad, width: each, height: row)
            }
        }
        scroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: listHeight)
        list.fit(width: bounds.width)
    }

    func apply(_ theme: RemoteLayerHelper.Theme) {
        apply(SidebarPalette(theme: theme))
    }

    /// cmux's keyboard came to the sidebar or left it: the arrow keys' row shows only while it is here.
    func paneFocused(_ focused: Bool) {
        list.paneFocused = focused
    }

    private func apply(_ palette: SidebarPalette) {
        list.palette = palette
    }

    @objc private func crashNow() { misbehavior.crash() }
    @objc private func hangNow() { misbehavior.hang() }
    @objc private func quitNow() { misbehavior.quit() }
}

/// The rows, as the scroll view's document: it lays them out, and takes the mouse and the keyboard for all of them.
final class SidebarListView: NSView {
    var palette = SidebarPalette() { didSet { rows.forEach { $0.palette = palette } } }
    private let data: any SidebarDataSource
    private var rows: [SidebarRowView] = []
    private var metrics = SidebarLayout(width: 0, workspaceCount: 0)
    /// The row under the pointer.
    private var hovered: Int? { didSet { if hovered != oldValue { mark() } } }
    /// The row the arrow keys are on; shown while the list has the keyboard.
    private var cursor: Int? { didSet { if cursor != oldValue { mark() } } }
    private var hasKeyboard = false { didSet { if hasKeyboard != oldValue { mark() } } }
    /// cmux's keyboard is in the sidebar (cmux says when it leaves and comes back).
    var paneFocused = true { didSet { if paneFocused != oldValue { mark() } } }

    init(data: any SidebarDataSource) {
        self.data = data
        super.init(frame: .zero)
        reload()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { "Workspaces" }

    /// Shows the data's rows: one view per row, kept across reloads.
    func reload() {
        let entries = data.snapshot.entries
        while rows.count > entries.count { rows.removeLast().removeFromSuperview() }
        for (index, entry) in entries.enumerated() {
            if index < rows.count {
                rows[index].entry = entry
            } else {
                let row = SidebarRowView(entry: entry)
                row.palette = palette
                rows.append(row)
                addSubview(row)
            }
            rows[index].isChief = index == 0
            rows[index].onPress = { [weak self] in self?.choose(index) }
        }
        if let cursor, cursor >= rows.count { self.cursor = rows.isEmpty ? nil : rows.count - 1 }
        if let hovered, hovered >= rows.count { self.hovered = nil }
        fit(width: metrics.width)
        mark()
    }

    /// Sizes the list for the sidebar's width: as tall as its rows, so the scroll view scrolls when they do not fit.
    func fit(width: CGFloat) {
        metrics = SidebarLayout(width: width, workspaceCount: max(rows.count - 1, 0))
        setFrameSize(NSSize(width: width, height: metrics.contentHeight))
        for (index, row) in rows.enumerated() {
            row.metrics = metrics
            row.frame = metrics.rowFrame(index)
        }
    }

    private func mark() {
        let selected = data.snapshot.selectedIndex
        for (index, row) in rows.enumerated() {
            row.isSelected = index == selected
            row.isHovered = index == hovered
            row.hasKeyboardCursor = hasKeyboard && paneFocused && index == cursor
        }
    }

    private func row(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), let index = metrics.index(atY: point.y), rows.indices.contains(index) else { return nil }
        return index
    }

    private func choose(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        cursor = index
        data.select(rows[index].entry.id)
    }

    // The pointer: cmux forwards it, and the SDK replays it on this view's tracking area.

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovered = row(at: event) }
    override func mouseMoved(with event: NSEvent) { hovered = row(at: event) }
    override func mouseExited(with event: NSEvent) { hovered = nil }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let index = row(at: event) { choose(index) }
    }

    // The keyboard, once a click gave the list cmux's keyboard: up and down move, Return or Space chooses. cmux's own
    // shortcuts never arrive here (its key router takes them first).

    override func becomeFirstResponder() -> Bool {
        hasKeyboard = true
        if cursor == nil { cursor = data.snapshot.selectedIndex }
        return true
    }

    override func resignFirstResponder() -> Bool {
        hasKeyboard = false
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: moveCursor(by: 1)
        case 126: moveCursor(by: -1)
        case 36, 76, 49:
            if let cursor { choose(cursor) }
        default: break  // nothing else is the list's; passing it up would only beep
        }
    }

    private func moveCursor(by delta: Int) {
        guard !rows.isEmpty else { return }
        let next = data.snapshot.index(from: cursor, by: delta)
        cursor = next
        if rows.indices.contains(next) { scrollToVisible(rows[next].frame.insetBy(dx: 0, dy: -SidebarLayout.top)) }
    }

    // A right click: a menu for the row under it. Menus open as the helper's own windows and work in cmux.

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = row(at: event) else { return nil }
        let entry = rows[index].entry
        let menu = NSMenu(title: entry.title)
        let open = menu.addItem(withTitle: "Open", action: #selector(openFromMenu(_:)), keyEquivalent: "")
        open.target = self
        open.representedObject = entry.id
        let copy = menu.addItem(withTitle: "Copy Title", action: #selector(copyTitleFromMenu(_:)), keyEquivalent: "")
        copy.target = self
        copy.representedObject = entry.title
        return menu
    }

    @objc private func openFromMenu(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let index = rows.firstIndex(where: { $0.entry.id == id }) else { return }
        choose(index)
    }

    @objc private func copyTitleFromMenu(_ item: NSMenuItem) {
        guard let title = item.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(title, forType: .string)
    }
}
