import AppKit
import CmuxNextDesign
import QuartzCore

/// Owns the group editor bubble. Every item emits one `TabGroupCommand`
/// (an action id for the App's registry); the editor never edits state.
final class TabGroupEditorController {
    var onCommand: ((TabGroupCommand) -> Void)?
    /// The editor's More row: the group's full menu (the strip shows it under the chip).
    var onMore: ((TabGroupID) -> Void)?
    var onClose: (() -> Void)?
    private var panel: TabGroupEditorPanel?
    private(set) var shownGroupID: TabGroupID?
    private var pendingGroupID: TabGroupID?

    var isVisible: Bool { shownGroupID != nil }

    /// `themeAnchor` is the tab strip; the editor draws in its theme scope.
    func show(group: TabGroupItem, anchor: CGRect, parent: NSWindow, themeAnchor: NSView) {
        pendingGroupID = nil
        let panel = panel ?? TabGroupEditorPanel()
        self.panel = panel
        panel.onCommand = { [weak self] command in self?.onCommand?(command) }
        panel.onMore = { [weak self] id in self?.onMore?(id) }
        panel.onClose = { [weak self] in
            self?.shownGroupID = nil
            self?.onClose?()
        }
        shownGroupID = group.id
        panel.configure(group)
        panel.adoptThemeScope(of: themeAnchor)
        panel.present(below: anchor, parent: parent)
    }

    /// Refreshes the visible editor (color or saved state changed elsewhere).
    func update(group: TabGroupItem) {
        guard shownGroupID == group.id else { return }
        panel?.configure(group)
    }

    func hide() {
        pendingGroupID = nil
        guard shownGroupID != nil else {
            if let panel, !panel.isVisible { panel.closeNow() }
            return
        }
        if let panel, !panel.isVisible || panel.parent?.isVisible != true {
            panel.closeNow()
        } else {
            panel?.dismiss()
        }
    }

    /// Closes the underlying panel synchronously without animating (teardown / tests).
    func closePanel() {
        pendingGroupID = nil
        shownGroupID = nil
        guard let panel else { return }
        self.panel = nil
        panel.onClose = nil
        panel.closeNow()
    }

    /// Opens the editor under `group`'s chip in `strip` now, or on the next sync that renders it.
    func requestOpen(_ group: TabGroupID, in strip: TabStripView) {
        guard strip.isShownInWindow else { pendingGroupID = nil; return }
        pendingGroupID = group
        openPending(in: strip)
    }

    /// Refreshes an open editor and opens a queued post-create editor once `strip` lays out its chip.
    func sync(in strip: TabStripView) {
        if let shown = shownGroupID {
            if let group = strip.groups.byID[shown] { update(group: group) } else { hide() }
        }
        openPending(in: strip)
    }

    private func openPending(in strip: TabStripView) {
        guard let pending = pendingGroupID, strip.isShownInWindow,
              strip.groups.byID[pending] != nil, strip.groups.chips[pending] != nil else { return }
        pendingGroupID = nil
        strip.reveal(.groupChip(pending), animated: false)
        strip.showGroupEditor(for: pending)
    }

    /// Opens the editor under `group`'s header in `list` now, or on the next layout that renders it.
    func requestOpen(_ group: TabGroupID, in list: VerticalTabListView) {
        guard list.window != nil, !list.isHiddenOrHasHiddenAncestor else { pendingGroupID = nil; return }
        pendingGroupID = group
        openPending(in: list)
    }

    /// Refreshes an open editor and opens a queued post-create editor once `list` lays out its header.
    func sync(in list: VerticalTabListView) {
        if let shown = shownGroupID {
            if let group = list.model.group(shown) { update(group: group) } else { hide() }
        }
        openPending(in: list)
    }

    private func openPending(in list: VerticalTabListView) {
        guard let pending = pendingGroupID, let window = list.window, !list.isHiddenOrHasHiddenAncestor,
              let group = list.model.group(pending),
              let row = list.listLayout.rows.first(where: { $0.kind == .groupHeader(pending) }) else { return }
        pendingGroupID = nil
        var scrolled = false
        if row.frame.minY < list.scrollOffset {
            list.scrollOffset = max(0, row.frame.minY - list.metrics.verticalPadding)
            scrolled = true
        } else if row.frame.maxY > list.scrollOffset + list.bounds.height {
            list.scrollOffset = row.frame.maxY + list.metrics.verticalPadding - list.bounds.height
            scrolled = true
        }
        if scrolled {
            list.clampScroll()
            list.updateAccessibilityRows()
            list.needsDisplay = true
        }
        onCommand = { [weak list] command in list?.model.send(.group(command)) }
        onClose = { [weak list] in list?.collapseIfPointerLeft() }
        onMore = { [weak list] id in
            guard let list, let menu = list.contextMenuProvider?(.group(id)), !menu.items.isEmpty,
                  let current = list.listLayout.rows.first(where: { $0.kind == .groupHeader(id) }) else { return }
            list.trackMenu(menu)
            let frame = list.viewRect(current.frame)
            menu.popUp(positioning: nil, at: CGPoint(x: frame.minX, y: frame.maxY + 2), in: list)
        }
        let anchor = window.convertToScreen(list.convert(list.viewRect(row.frame), to: nil))
        show(group: group, anchor: anchor, parent: window, themeAnchor: list)
    }
}

/// Liquid Glass bubble: name field, color swatches, and group actions.
final class TabGroupEditorPanel: ActiveAppKeyPanel, NSTextFieldDelegate, FullScreenFollowingChild {
    var onCommand: ((TabGroupCommand) -> Void)?
    var onMore: ((TabGroupID) -> Void)?
    var onClose: (() -> Void)?

    private let nameField = NSTextField()
    private let field = NSView()
    /// The bubble's material: glass, or opaque under Reduce Transparency.
    private(set) var glass: OverlaySurfaceView?
    private weak var popupHost: PopupHostView?
    private var swatches: [TabGroupSwatchView] = []
    /// After the palette dots: a custom color from the system color panel (cx-wqn5).
    private let customSwatch = GroupCustomSwatchView(label: Strings.editorCustomColor)
    private let colorPanel = GroupColorPanel.shared
    private var saveRow: TabGroupEditorRow?
    private var group: TabGroupItem?
    private var dismissing = false
    /// The chip the editor opened from (screen coordinates), where it closes to.
    private var anchor: CGRect = .zero
    /// Bumped by every open and close, so a finished close that a reopen and
    /// a second close overtook leaves the panel to the newer close.
    private var generation = 0

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        let content = ThemeHookView()
        let glass = Glass.makeMenuPanel(content: content)
        let host = adoptPopupStyle(card: glass)
        let container = Metrics.buttonContainer(padding: Metrics.space5)
        host.cornerRadius = container.outerRadius
        popupHost = host
        self.glass = glass
        // Adopting a scope and every theme change of it repaint the content.
        content.onThemeChange = { [weak self] in self?.applyColors() }
        build(in: content)
        setAccessibilityLabel(Strings.axGroupEditor)
        // Shown without the keys (app inactive): close once another window takes them.
        onKeyElsewhere = { [weak self] in self?.dismiss() }
    }

    override var canBecomeMain: Bool { false }

    private func build(in content: NSView) {
        nameField.placeholderString = Strings.editorNamePlaceholder
        nameField.font = Typography.body
        nameField.isBezeled = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.delegate = self
        nameField.lineBreakMode = .byTruncatingTail
        field.wantsLayer = true
        field.layer?.cornerRadius = Metrics.buttonContainer(padding: Metrics.space5).childRadius
        field.layer?.cornerCurve = .continuous
        nameField.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(nameField)

        swatches = GroupColor.allCases.map { color in
            let swatch = TabGroupSwatchView(color: color)
            swatch.onPick = { [weak self] picked in self?.pick(picked) }
            return swatch
        }
        customSwatch.onPress = { [weak self] in self?.pickCustom() }
        let swatchRow = NSStackView(views: swatches + [customSwatch])
        swatchRow.spacing = Metrics.space2
        swatchRow.distribution = .equalSpacing

        let separator = HairlineView()
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let save = row(Strings.editorSave) { [weak self] group in group.isSaved ? .unsave(group.id) : .save(group.id) }
        saveRow = save
        let rows = [
            row(Strings.editorNewTab) { .newTab($0.id) },
            row(Strings.editorUngroup) { .ungroup($0.id) },
            row(Strings.editorClose) { .close($0.id) },
            row(Strings.editorMoveToNewWindow) { .moveToNewWindow($0.id) },
            save,
            moreRow(),
        ]
        let stack = NSStackView(views: [field, swatchRow, separator] + rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.space2
        stack.setCustomSpacing(Metrics.space4, after: field)
        stack.setCustomSpacing(Metrics.space4, after: swatchRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        let p = Metrics.space5
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: p),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: p),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -p),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -p),
            field.heightAnchor.constraint(equalToConstant: Metrics.controlHeight),
            nameField.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: Metrics.space4),
            nameField.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -Metrics.space4),
            nameField.centerYAnchor.constraint(equalTo: field.centerYAnchor),
        ] + ([field, swatchRow, separator] + rows).map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
    }

    private func applyColors() {
        guard let glass else { return }
        glass.applyTheme()
        glass.performWithTheme {
            nameField.textColor = Palette.textPrimary
            nameField.applyThemedPlaceholder(Strings.editorNamePlaceholder)
            field.layer?.backgroundColor = Palette.hoverFill.cgColor
        }
        styleFieldEditor()
    }

    private func row(_ title: String, command: @escaping (TabGroupItem) -> TabGroupCommand) -> TabGroupEditorRow {
        let row = TabGroupEditorRow(title: title)
        row.onPress = { [weak self] in
            guard let self, let group = self.group else { return }
            self.commitName()
            self.onCommand?(command(group))
            self.dismiss()
        }
        return row
    }

    /// The group's full menu (icon, moves, collapse, configured rows), one row away as in the sidebar editor.
    private func moreRow() -> TabGroupEditorRow {
        let row = TabGroupEditorRow(title: Strings.paneMore)
        row.onPress = { [weak self] in
            guard let self, let id = self.group?.id else { return }
            self.commitName()
            self.dismiss()
            self.onMore?(id)
        }
        return row
    }

    func configure(_ group: TabGroupItem) {
        let renamed = self.group?.id != group.id || nameField.currentEditor() == nil
        self.group = group
        if renamed { nameField.stringValue = group.name }
        for swatch in swatches { swatch.isChosen = .palette(swatch.color) == group.tint }
        if case .custom = group.tint { customSwatch.custom = group.tint } else { customSwatch.custom = nil }
        customSwatch.isChosen = customSwatch.custom != nil
        saveRow?.title = group.isSaved ? Strings.editorUnsave : Strings.editorSave
    }

    private func pick(_ color: GroupColor) {
        guard let group, group.tint != .palette(color) else { return }
        onCommand?(.setColor(group.id, .palette(color)))
    }

    /// Opens the system color panel for this group. The bubble closes when the panel takes the
    /// keys; the colors the person settles on still go to the group.
    private func pickCustom() {
        guard let group else { return }
        let id = group.id
        colorPanel.open(current: group.tint) { [weak self] tint in self?.onCommand?(.setColor(id, tint)) }
    }

    private func commitName() {
        guard let group, nameField.stringValue != group.name else { return }
        self.group?.name = nameField.stringValue
        onCommand?(.rename(group.id, name: nameField.stringValue))
    }

    func present(below anchor: CGRect, parent: NSWindow) {
        dismissing = false
        ignoresMouseEvents = false
        self.anchor = anchor
        generation += 1
        // Restore the whole card before ordering it front, including during a closing fade.
        showPopupAtOnce()
        if self.parent !== parent {
            self.parent?.removeChildWindow(self)
            parent.addChildWindow(self, ordered: .above)
        }
        let container = Metrics.buttonContainer(padding: Metrics.space5)
        popupHost?.cornerRadius = container.outerRadius
        field.layer?.cornerRadius = container.childRadius
        glass?.layoutSubtreeIfNeeded()
        let size = glass?.fittingSize ?? .zero
        // Under the chip, on its leading edge (the one popup placement, `PopupAnchor`).
        let card = PopupAnchor(rect: anchor, edge: .leading, gap: Metrics.space2)
            .cardFrame(size: size, visible: (parent.screen ?? NSScreen.main)?.visibleFrame)
        setFrame(PopupStyle.standard.windowFrame(forCard: card), display: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(nameField)
        styleFieldEditor()
    }

    /// Gray selection and caret: the system accent (blue) never shows in chrome.
    private func styleFieldEditor() {
        guard let editor = nameField.currentEditor() as? NSTextView else { return }
        nameField.performWithTheme {
            editor.selectedTextAttributes = [.backgroundColor: Palette.selectionFill.blended(withFraction: 0.5, of: Palette.textSecondary) ?? Palette.selectionFill]
            editor.insertionPointColor = Palette.caret
        }
    }

    func closeNow() {
        dismissing = true
        generation += 1
        ignoresMouseEvents = true
        onClose?()
        resetPopupScale()
        parent?.removeChildWindow(self)
        close()
    }

    func dismiss() {
        guard !dismissing, isVisible else { return }
        commitName()
        // The keys go back to the window under it now, not when the fade ends.
        makeFirstResponder(nil)
        if parent?.isVisible != true {
            closeNow()
            return
        }
        dismissing = true
        ignoresMouseEvents = true
        if isKeyWindow, let parent, parent.isVisible { parent.makeKey() }
        onClose?()
        generation += 1
        let closing = generation
        closePopup(pivot: popupPivot(toward: anchor)) { [weak self] in
            // A reopen during the close keeps the panel.
            guard let self, self.dismissing, self.generation == closing else { return }
            self.parent?.removeChildWindow(self)
            self.close()
            self.resetPopupScale()
        }
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss()
    }

    // Return commits the name and closes.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            dismiss()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            dismiss()
            return true
        }
        return false
    }
}
