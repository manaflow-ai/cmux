import AppKit
import CmuxAgentBrands
import CmuxNextDesign
import CmuxNextIcons

/// One chat in the Priority view: the title and its project or machine tag on the first line with
/// the state chip at the right, then up to two lines of its latest message. The pointer over the
/// row swaps the chip for its actions (mark read, pin, snooze, archive); a click opens the chat, and
/// a press that moves past the sidebar's drag threshold drags the row instead (`onDrag`). The
/// buttons and the right-click menu run the same registered actions (the App maps them). A row whose
/// chat's one pending tool permission the App can answer (`entry.answerRequest`) gets Allow and Deny on a
/// line of their own under the preview, and y and n while it has the keyboard focus; each answers
/// that request only.
final class SidebarPriorityRowView: NSView {
    private(set) var entry: SidebarPriorityEntry
    var onAction: ((SidebarPriorityAction) -> Void)?
    /// The row is dragged: how far the pointer moved down since the press (up is negative), and
    /// whether it was released there.
    var onDrag: ((SidebarPriorityRowView, _ offset: CGFloat, _ ended: Bool) -> Void)?
    /// Where the press went down (window points), and whether it has moved far enough to drag.
    private var pressStart: NSPoint?
    private var dragging = false
    private var pressCancelled = false
    /// The pointer's last window point in this press: an edge autoscroll frame reads it while the row is held.
    private var lastWindowPoint: NSPoint?
    enum MoveDirection { case earlier, later }
    /// Control-Option-Up or -Down while the row has focus, or VoiceOver's Move Earlier or Move Later:
    /// the row moves one place and keeps it, as a drag there would.
    var onMove: ((MoveDirection) -> Void)?
    /// Where the panel last placed the row (`SidebarPriorityPanelView.placeRows`); nil while a drag holds it elsewhere.
    var slot: NSRect?

    private let title = ChromeLabel(labelWithString: "")
    private let agentIcon = DecorativeImageView()
    private let machineIcon = DecorativeImageView()
    /// The harness has a registered mark, drawn in the text colour; else the stable fallback colour tints the glyph.
    private var hasBrandMark = false
    private let placeLabel = ChromeLabel(labelWithString: "")
    private let preview = ChromeLabel(wrappingLabelWithString: "")
    private let chip = ChromeLabel(labelWithString: "")
    private let indicator = StatusIndicatorView()
    private let unreadDot = CALayer()
    private let markRead = SidebarIconButton(symbol: "checkmark.circle", label: Strings.priorityMarkRead)
    private let pin = SidebarIconButton(symbol: "pin", label: Strings.priorityPin)
    private let snooze = SidebarIconButton(symbol: "moon.zzz", label: Strings.prioritySnooze)
    private let archive = SidebarIconButton(symbol: "archivebox", label: Strings.priorityArchive)
    private var actionButtons: [SidebarIconButton] { [markRead, pin, snooze, archive] }
    let answers = SidebarAnswerButtons()
    private var pointerHover: PointerHover?
    private var isHovered = false { didSet { if isHovered != oldValue { needsLayout = true; needsDisplay = true } } }
    /// The chip says the row's state in words (`sidebar.priorityView.statusWords`), not only a working
    /// row's time. Off by default: the status mark alone.
    var statusWords = false {
        didSet {
            guard statusWords != oldValue else { return }
            chip.stringValue = chipLine(now: Date())
            needsLayout = true
        }
    }

    init(entry: SidebarPriorityEntry) {
        self.entry = entry
        super.init(frame: .zero)
        wantsLayer = true
        title.lineBreakMode = .byTruncatingTail
        placeLabel.lineBreakMode = .byTruncatingTail
        preview.maximumNumberOfLines = 2
        preview.truncatesLastVisibleLine = true
        [agentIcon, machineIcon, title, placeLabel, preview, chip, indicator].forEach(addSubview)
        layer?.addSublayer(unreadDot)
        for button in actionButtons { addSubview(button) }
        addSubview(answers)
        answers.onAnswer = { [weak self] allow in self?.answer(allow: allow) }
        markRead.onPress = { [weak self] in self.map { $0.onAction?(.markRead($0.entry.id)) } }
        pin.onPress = { [weak self] in self.map { $0.onAction?(.togglePin($0.entry.id)) } }
        snooze.onPress = { [weak self] in self.map { $0.onAction?(.snooze($0.entry.id)) } }
        archive.onPress = { [weak self] in self.map { $0.onAction?(.archive($0.entry.id)) } }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        pointerHover = PointerHover(self) { [weak self] hovering in self?.isHovered = hovering }
        configure(entry)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Route row presses to this view so dragging works when the pointer starts over the title,
    /// preview, chip, or status subviews. Action buttons keep their own hit targets.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // FlippedDocument forwards its document-space point directly to each child. Convert it
        // into this row's coordinates before checking bounds and button frames; otherwise only the
        // first row (whose origin is zero) receives hits.
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        for button in actionButtons where !button.isHidden && button.frame.contains(local) {
            return button.hitTest(convert(local, to: button)) ?? button
        }
        if !answers.isHidden {
            let inAnswers = answers.convert(local, from: self)
            for button in [answers.allow, answers.deny] where button.frame.contains(inAnswers) { return button }
        }
        return self
    }

    func configure(_ entry: SidebarPriorityEntry) {
        self.entry = entry
        title.stringValue = entry.title
        let markSize = SidebarStyle.kindGlyphSize
        let brandMark = entry.brand.flatMap { AgentBrandCatalog.templateImage(brand: $0, size: markSize) }
        hasBrandMark = brandMark != nil
        agentIcon.image = brandMark ?? NSImage.icon(symbol: "person.crop.circle", size: markSize)
        machineIcon.image = entry.machine.map { _ in NSImage.icon(.machineRemote, size: markSize) }
        machineIcon.isHidden = entry.machine == nil
        if let machine = entry.machine {
            machineIcon.contentTintColor = Self.machineColor(machine)
        }
        placeLabel.stringValue = [entry.machine, entry.project].compactMap(\.self).joined(separator: " · ")
        preview.stringValue = entry.preview ?? ""
        preview.isHidden = entry.preview == nil
        chip.stringValue = chipLine(now: Date())
        indicator.configure(Self.indicatorState(entry.state))
        pin.label = entry.pinTitle
        markRead.isEnabled = entry.canMarkRead
        answers.isHidden = !entry.answerable
        // A press answers the request it began on: a new request (or none) drops one in flight.
        answers.target = entry.answerRequest.map { "\(entry.id)\u{1F}\($0)" }
        setAccessibilityLabel([entry.title, entry.machine, Self.chipText(entry.state, now: Date()), entry.preview].compactMap(\.self).joined(separator: ", "))
        needsLayout = true
        needsDisplay = true
    }

    /// Refreshes a working chip's elapsed time; true when its text changed. A row whose text reads the same is untouched.
    @discardableResult func tick(now: Date) -> Bool {
        guard case .working = entry.state else { return false }
        let text = chipLine(now: now)
        guard text != chip.stringValue else { return false }
        chip.stringValue = text
        needsLayout = true
        return true
    }

    static func chipText(_ state: SidebarPriorityEntry.State, now: Date) -> String {
        switch state {
        case .needsYou: Strings.priorityNeedsYou
        case .done: Strings.priorityDone
        case .failed: Strings.priorityFailed
        case .lost: Strings.priorityLost
        case .ciFailing: Strings.priorityCIFailing
        case .working(let since):
            since.flatMap { elapsed(from: $0, to: now) }.map(Strings.priorityWorking(for:)) ?? Strings.priorityWorking
        case .idle: Strings.priorityIdle
        }
    }

    /// Visible status text is limited to a working duration; the indicator carries the routine
    /// state, so every row does not repeat a status word beside its harness icon.
    static func visibleChipText(_ state: SidebarPriorityEntry.State, now: Date) -> String {
        guard case .working(let since) = state else { return "" }
        return since.flatMap { elapsed(from: $0, to: now) } ?? ""
    }

    /// With status words (`sidebar.priorityView.statusWords`) every row but an idle one says its state
    /// ("Needs you", "Done", "Working 5m"); without, only a working row's time shows.
    static func visibleChipText(_ state: SidebarPriorityEntry.State, now: Date, statusWords: Bool) -> String {
        guard statusWords else { return visibleChipText(state, now: now) }
        return state == .idle ? "" : chipText(state, now: now)
    }

    private func chipLine(now: Date) -> String { Self.visibleChipText(entry.state, now: now, statusWords: statusWords) }

    /// "5m", "2h": the largest whole unit, nil under a minute.
    static func elapsed(from start: Date, to now: Date) -> String? {
        let seconds = now.timeIntervalSince(start)
        guard seconds >= 60 else { return nil }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.minute, .hour, .day]
        return formatter.string(from: seconds)
    }

    /// Attention for needs you, danger for failed, lost or Red CI, dim otherwise; workspace rows use it too.
    static func chipColor(_ state: SidebarPriorityEntry.State) -> NSColor {
        switch state {
        case .needsYou: Palette.attention
        case .failed, .lost, .ciFailing: Palette.danger
        case .done, .working, .idle: Palette.textTertiary
        }
    }

    static func indicatorState(_ state: SidebarPriorityEntry.State) -> StatusIndicatorState {
        switch state {
        case .needsYou: .waiting
        case .working: .working
        case .failed, .lost, .ciFailing: .error
        case .done, .idle: .idle
        }
    }

    /// The row's height at the current type sizes: padding, the title line, two preview lines, and
    /// the Allow and Deny line of an answerable row.
    static func height(hasPreview: Bool, answerable: Bool = false) -> CGFloat {
        let titleLine = ceil(SidebarStyle.titleFont.boundingRectForFont.height)
        let previewLines = hasPreview ? ceil(SidebarStyle.subtitleFont.boundingRectForFont.height) * 2 + Metrics.space1 : 0
        return Metrics.space2 * 2 + titleLine + previewLines + (answerable ? answerLine + Metrics.space1 : 0)
    }

    /// `entry`'s row height.
    static func height(_ entry: SidebarPriorityEntry) -> CGFloat {
        height(hasPreview: entry.preview != nil, answerable: entry.answerable)
    }

    /// The Allow and Deny line's height: the chips' text and their padding.
    static var answerLine: CGFloat {
        ceil(max(SidebarStyle.subtitleFont.boundingRectForFont.height, Typography.caption.boundingRectForFont.height)) + Metrics.space1
    }

    override func layout() {
        super.layout()
        indicator.dotDiameter = SidebarStyle.statusDotSize // the unread dot's diameter (Lawrence msg 19696)
        let b = bounds, inset = SidebarStyle.horizontalInset, pad = Metrics.space2
        title.font = SidebarStyle.titleFont
        placeLabel.font = SidebarStyle.titleFont
        preview.font = SidebarStyle.subtitleFont
        chip.font = SidebarStyle.subtitleFont
        let lineHeight = ceil(SidebarStyle.titleFont.boundingRectForFont.height)
        // The sidebar's one icon and text columns (SidebarStyle), not a local inset.
        let iconSide = SidebarStyle.kindGlyphSize
        let textInset = SidebarStyle.leadingTextX(leading: inset)
        agentIcon.frame = NSRect(x: SidebarStyle.iconColumnCenterX(leading: inset) - iconSide / 2,
                                 y: pad + (lineHeight - iconSide) / 2, width: iconSide, height: iconSide)
        var trailing = b.width - inset
        // The pointer over the row shows its actions in the chip's place.
        let button = lineHeight
        for (index, view) in actionButtons.reversed().enumerated() {
            view.isHidden = !isHovered
            view.frame = NSRect(x: trailing - CGFloat(index + 1) * button, y: pad, width: button, height: button)
        }
        chip.isHidden = isHovered || chip.stringValue.isEmpty
        indicator.isHidden = isHovered || !indicator.state.isVisible
        unreadDot.isHidden = isHovered || !entry.unread
        if isHovered {
            trailing -= CGFloat(actionButtons.count) * button + Metrics.space1
        } else {
            let chipSize = chip.naturalSize
            chip.frame = NSRect(x: trailing - chipSize.width, y: pad + (lineHeight - chipSize.height) / 2,
                                width: chipSize.width, height: chipSize.height)
            trailing = chip.frame.minX - Metrics.space1
            let mark = SidebarStyle.indicatorSize
            if indicator.state.isVisible {
                indicator.frame = NSRect(x: trailing - mark, y: pad + (lineHeight - mark) / 2, width: mark, height: mark)
                trailing = indicator.frame.minX - Metrics.space1
            }
            let dot = SidebarStyle.statusDotSize
            unreadDot.frame = CGRect(x: trailing - dot, y: pad + (lineHeight - dot) / 2, width: dot, height: dot)
            unreadDot.cornerRadius = dot / 2
            if entry.unread { trailing = unreadDot.frame.minX - Metrics.space1 }
        }
        let textWidth = max(0, trailing - textInset)
        let machineMark = machineIcon.isHidden ? 0 : iconSide + Metrics.space1
        let tagWidth = placeLabel.stringValue.isEmpty ? 0 : min(placeLabel.naturalSize.width + machineMark, textWidth * 0.4)
        let titleWidth = min(title.naturalSize.width, textWidth - tagWidth - (tagWidth > 0 ? Metrics.space2 : 0))
        title.frame = NSRect(x: textInset, y: pad, width: max(0, titleWidth), height: lineHeight)
        let placeX = title.frame.maxX + Metrics.space2
        if !machineIcon.isHidden {
            machineIcon.frame = NSRect(x: placeX, y: pad + (lineHeight - iconSide) / 2,
                                       width: iconSide, height: iconSide)
        } else {
            machineIcon.frame = .zero
        }
        placeLabel.frame = NSRect(x: placeX + machineMark, y: pad,
                                  width: max(0, tagWidth - machineMark), height: lineHeight)
        let previewTop = pad + lineHeight + Metrics.space1
        // The full row's lines, not the bounds': an opening or closing slot clips them, never squeezes them.
        let answerHeight = entry.answerable ? Self.answerLine + Metrics.space1 : 0
        let fullHeight = Self.height(entry)
        preview.frame = NSRect(x: textInset, y: previewTop, width: max(0, b.width - inset - textInset),
                               height: max(0, fullHeight - previewTop - pad - answerHeight))
        // Allow and Deny at the trailing edge of their own line, under the preview.
        let answerWidth = min(answers.naturalWidth, max(0, b.width - inset - textInset))
        answers.frame = NSRect(x: b.width - inset - answerWidth, y: fullHeight - pad - Self.answerLine,
                               width: answerWidth, height: Self.answerLine)
    }

    override func updateLayer() {
        performWithTheme {
            title.textColor = Palette.textPrimary
            agentIcon.contentTintColor = hasBrandMark ? Palette.textPrimary
                : entry.agentColor.map(SidebarStyle.color) ?? Palette.textSecondary
            let placeColor = entry.machine.map(Self.machineColor) ?? Palette.textTertiary
            placeLabel.textColor = placeColor
            preview.textColor = Palette.textSecondary
            chip.textColor = Self.chipColor(entry.state)
            unreadDot.backgroundColor = Palette.notificationBlue.cgColor
            if let layer {
                layer.cornerRadius = SidebarStyle.rowCornerRadius
                ChromeHover.paint(layer, isHovered ? Palette.hoverFill : nil, animated: window != nil)
            }
        }
    }

    /// A machine's tag takes its identity color (MachineColor: the person's pick, else a stable
    /// theme accent), so it matches the machine's sidebar rows, tabs and chips; as text, raised to
    /// read on the row in every state (MachineColor.rowTextColor).
    static func machineColor(_ machine: String) -> NSColor {
        MachineColor(name: machine).rowTextColor
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressCancelled = false
        pressStart = event.locationInWindow
        lastWindowPoint = event.locationInWindow
        dragging = false
    }

    /// Past the threshold (a click's jitter never drags, as in the main list) the press drags the row.
    override func mouseDragged(with event: NSEvent) {
        guard let start = pressStart else { return }
        let point = event.locationInWindow
        lastWindowPoint = event.locationInWindow
        if !dragging { dragging = SidebarPress.movedPastThreshold(from: start, to: point) }
        if dragging { onDrag?(self, start.y - point.y, false) }
    }

    /// The App's menu for the row's chat (`SidebarContextTarget.priorityChat`): the same actions as
    /// the hover buttons.
    override func menu(for event: NSEvent) -> NSMenu? {
        let sidebar = sequence(first: superview, next: { $0?.superview }).lazy.compactMap { $0 as? SidebarView }.first
        return NSMenu.withoutSystemItems(sidebar?.contextMenuProvider?(.priorityChat(entry.id)))
    }

    override func mouseUp(with event: NSEvent) {
        lastWindowPoint = event.locationInWindow
        if pressCancelled {
            pressCancelled = false
            pressStart = nil
            dragging = false
            return
        }
        let start = pressStart, dragged = dragging
        pressStart = nil
        dragging = false
        if dragged, let start {
            onDrag?(self, start.y - event.locationInWindow.y, true)
            return
        }
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onAction?(.open(entry.id))
    }

    var heldWindowPoint: NSPoint? { lastWindowPoint }

    func cancelPress() {
        pressCancelled = true
        pressStart = nil
        dragging = false
    }

    /// Allow (once) or Deny the request the row shows now.
    private func answer(allow: Bool) {
        guard let request = entry.answerRequest else { return }
        onAction?(.answer(entry.id, request: request, allow: allow))
    }

    override func keyDown(with event: NSEvent) {
        // y allows once and n denies while the row has the focus and its chat can be answered here.
        if entry.answerable, let key = SidebarAnswerKey(event) {
            answer(allow: key.allows)
            return
        }
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        guard flags == [.control, .option] else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .upArrow?: onMove?(.earlier)
        case .downArrow?: onMove?(.later)
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions = super.accessibilityCustomActions() ?? []
        actions.append(NSAccessibilityCustomAction(name: Strings.priorityMoveEarlier) { [weak self] in self?.onMove?(.earlier); return self != nil })
        actions.append(NSAccessibilityCustomAction(name: Strings.priorityMoveLater) { [weak self] in self?.onMove?(.later); return self != nil })
        if entry.answerable {
            for (name, allow) in [(Strings.answerAllowLabel, true), (Strings.answerDenyLabel, false)] {
                actions.append(NSAccessibilityCustomAction(name: name) { [weak self] in
                    self?.answer(allow: allow)
                    return self != nil
                })
            }
        }
        return actions
    }

    override func accessibilityPerformPress() -> Bool {
        onAction?(.open(entry.id))
        return true
    }
}
