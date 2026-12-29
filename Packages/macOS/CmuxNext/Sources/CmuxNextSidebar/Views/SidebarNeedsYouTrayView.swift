import AppKit
import CmuxNextDesign

/// The session tree's needs-you tray (`SidebarNeedsYou`): docked at the bottom of the list, over it,
/// so a row never moves when the tray grows or shrinks (the list's scroll range grows by its height
/// instead). A header with the count, up to three sessions blocked on you (a glyph, the title, why,
/// and the path to it under), and a quiet line for the rest and for finished unread sessions.
/// Clicking an item goes to its row, opening the folds above it. Hidden while nothing needs you.
/// An item whose session's one pending tool permission the App can answer (``answerable``) shows
/// Allow and Deny in place of its reason, and takes y and n while it has the keyboard focus.
final class SidebarNeedsYouTrayView: NSView {
    static let shownItems = 3
    /// Goes to a session: an item, or the first finished unread one.
    var onOpen: ((WorkspaceID) -> Void)?
    /// The workspace the pointer currently hovers in the tray (nil on leave or when hidden/removed).
    var onHover: ((WorkspaceID?) -> Void)?
    /// Answers a waiting item's pending tool permission (by its request id): allow once (true) or deny.
    var onAnswer: ((WorkspaceID, String, Bool) -> Void)?
    private(set) var tray = SidebarNeedsYou()
    private(set) var hoveredID: WorkspaceID?
    private weak var hoveredLine: SidebarNeedsYouTrayLine?
    /// The workspaces whose waiting session the App can answer from here, each with its pending
    /// request's id (``SidebarView/showAnswerable(_:)``).
    private(set) var answerable: [WorkspaceID: String] = [:]
    private let header = SidebarRowView.label(font: SidebarStyle.headerFont)
    private let count = SidebarRowView.label(font: SidebarStyle.badgeFont)
    private let countFill = CALayer()
    /// An opaque sidebar-colored base under the tint: the tray floats over rows, which must not show through.
    private let backing = CALayer(), tintFill = CALayer()
    private let footnote = SidebarNeedsYouTrayLine()
    let rows = (0..<SidebarNeedsYouTrayView.shownItems).map { _ in SidebarNeedsYouTrayLine() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.surfaceCornerRadius
        layer?.masksToBounds = true
        let noActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull()]
        for sub in [backing, tintFill, countFill] { sub.actions = noActions }
        layer?.addSublayer(backing)
        layer?.addSublayer(tintFill)
        layer?.addSublayer(countFill)
        ([header, count] as [NSView]).forEach(addSubview)
        (rows + [footnote]).forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The height the tray takes at the bottom of the list; 0 while nothing needs you.
    var preferredHeight: CGFloat {
        guard !tray.isEmpty else { return 0 }
        let shown = CGFloat(min(tray.items.count, Self.shownItems))
        return Self.pad + Self.headerHeight + shown * Self.itemHeight + (footnoteText == nil ? 0 : Self.lineHeight) + Self.pad
    }

    /// Which items get Allow and Deny; only the shown items' rows change.
    func setAnswerable(_ answerable: [WorkspaceID: String]) {
        guard answerable != self.answerable else { return }
        self.answerable = answerable
        configureAnswers()
    }

    func show(_ tray: SidebarNeedsYou) {
        guard tray != self.tray else { return }
        self.tray = tray
        isHidden = tray.isEmpty
        header.setString(Strings.needsYou)
        count.setString(String(tray.items.count))
        count.isHidden = tray.items.isEmpty
        countFill.isHidden = tray.items.isEmpty
        for (n, row) in rows.enumerated() {
            let item = n < tray.items.count ? tray.items[n] : nil
            row.isHidden = item == nil
            guard let item else {
                row.targetID = nil
                row.onClick = nil
                row.onHover = nil
                continue
            }
            row.targetID = item.id
            row.configure(title: item.title, reason: Strings.needsYouReason(item), detail: item.path.joined(separator: " › "),
                          failed: item.reason == .failed)
            row.onClick = { [weak self] in self?.onOpen?(item.id) }
            row.onHover = { [weak self, weak row] hovering in
                guard let row else { return }
                self?.noteHover(line: row, hovering: hovering)
            }
            row.setAccessibilityLabel([item.title, Strings.needsYouReason(item), item.path.joined(separator: ", ")]
                .filter { !$0.isEmpty }.joined(separator: ", "))
        }
        configureAnswers()
        footnote.isHidden = footnoteText == nil
        footnote.configure(title: footnoteText ?? "", reason: "", detail: "", failed: false, quiet: true)
        footnote.setAccessibilityLabel(footnoteText)
        // The line goes to the first session the tray has no room for, else to the first finished unread one.
        let next = tray.items.count > Self.shownItems ? tray.items[Self.shownItems].id : tray.firstUnread
        footnote.targetID = !footnote.isHidden ? next : nil
        footnote.onClick = next.map { first in { [weak self] in self?.onOpen?(first) } }
        footnote.onHover = (!footnote.isHidden && next != nil) ? { [weak self, weak footnote] hovering in
            guard let footnote else { return }
            self?.noteHover(line: footnote, hovering: hovering)
        } : nil
        reconcileHoveredLine()
        setAccessibilityLabel(Strings.needsYouSummary(blocked: tray.items.count, unread: tray.unread))
        tint()
        needsLayout = true
    }

    func noteHover(line: SidebarNeedsYouTrayLine, hovering: Bool) {
        if hovering {
            hoveredLine = line
        } else if hoveredLine === line {
            hoveredLine = nil
        }
        reconcileHoveredLine()
    }

    private func reconcileHoveredLine() {
        if let line = hoveredLine, tray.isEmpty || line.isHidden || line.targetID == nil {
            hoveredLine = nil
        }
        let next = hoveredLine?.targetID
        guard next != hoveredID else { return }
        hoveredID = next
        onHover?(next)
    }

    /// Allow and Deny on each shown waiting item the App can answer; none on the others.
    private func configureAnswers() {
        for (n, row) in rows.enumerated() {
            let item = n < tray.items.count ? tray.items[n] : nil
            guard let item, item.reason == .waiting, let request = answerable[item.id] else {
                row.answers.target = nil
                row.onAnswer = nil
                continue
            }
            // A press answers the request it began on, never the next one in this slot.
            row.answers.target = "\(item.id)\u{1F}\(request)"
            row.onAnswer = { [weak self] allow in self?.onAnswer?(item.id, request, allow) }
        }
    }

    /// "+2 more · 7 finished, unread", or either half alone.
    private var footnoteText: String? {
        let more = tray.items.count - Self.shownItems
        let parts = [more > 0 ? Strings.needsYouMore(more) : nil, tray.unread > 0 ? Strings.needsYouUnread(tray.unread) : nil]
        let text = parts.compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    func tint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let blocked = !tray.items.isEmpty
        backing.backgroundColor = SidebarStyle.ground.withAlphaComponent(1).cgColor
        layer?.backgroundColor = nil
        tintFill.backgroundColor = (blocked ? Palette.attention.withAlphaComponent(0.08) : Palette.badgeFill).cgColor
        layer?.borderColor = (blocked ? Palette.attention.withAlphaComponent(0.4) : Palette.separator).cgColor
        layer?.borderWidth = Metrics.lineWidth(1)
        header.setColor(blocked ? Palette.attention : Palette.textSecondary)
        countFill.backgroundColor = Palette.attention.cgColor
        count.setColor(Palette.textOnPrimary)
        (rows + [footnote]).forEach { $0.tint() }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tint()
    }

    private static var pad: CGFloat { Metrics.space2 }
    private static var headerHeight: CGFloat { SidebarDensityTokens.rowHeight }
    private static var lineHeight: CGFloat { ceil(SidebarStyle.subtitleFont.pointSize + Metrics.space2) }
    private static var itemHeight: CGFloat { SidebarDensityTokens.rowHeight + lineHeight - Metrics.space1 }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        (backing.frame, tintFill.frame) = (bounds, bounds)
        let inset = SidebarStyle.horizontalInset, width = bounds.width - 2 * inset
        var y = Self.pad
        let h = header.naturalSize.height
        header.frame = NSRect(x: inset, y: y + (Self.headerHeight - h) / 2, width: ceil(header.naturalSize.width), height: h)
        let c = count.naturalSize
        let chip = NSRect(x: header.frame.maxX + Metrics.space2, y: y + (Self.headerHeight - c.height - 2) / 2,
                          width: ceil(c.width) + 2 * Metrics.space2, height: c.height + 2)
        countFill.frame = chip
        countFill.cornerRadius = Metrics.chipCornerRadius(height: chip.height)
        count.frame = NSRect(x: chip.minX + Metrics.space2, y: chip.minY + 1, width: ceil(c.width), height: c.height)
        y += Self.headerHeight
        for row in rows where !row.isHidden {
            row.frame = NSRect(x: inset / 2, y: y, width: width + inset, height: Self.itemHeight)
            y += Self.itemHeight
        }
        footnote.frame = NSRect(x: inset / 2, y: y, width: width + inset, height: Self.lineHeight)
    }
}

/// One line of the tray: a glyph, the title, why it waits on the right, and a dim second line.
/// An answerable line shows Allow and Deny where the reason was, and takes the keyboard focus for y and n.
final class SidebarNeedsYouTrayLine: NSView {
    var targetID: WorkspaceID?
    var onClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    private var pointerHover: PointerHover?
    /// Set while the line's session can be answered from here: Allow (true) or Deny.
    var onAnswer: ((Bool) -> Void)? {
        didSet {
            let answers = onAnswer != nil
            guard answers != (oldValue != nil) else { return }
            self.answers.isHidden = !answers
            reason.isHidden = answers
            if !answers, window?.firstResponder === self { FocusRoute(.system, "the Needs You tray was answered").moveKeyboard(in: window, to: nil) }
            needsLayout = true
        }
    }
    let answers = SidebarAnswerButtons()
    private let glyph = CALayer()
    private let title = SidebarRowView.label(font: SidebarStyle.titleFont)
    private let reason = SidebarRowView.label(font: SidebarStyle.subtitleFont)
    private let detail = SidebarRowView.label(font: SidebarStyle.subtitleFont)
    private var failed = false, quiet = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.insetCornerRadius
        glyph.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull()]
        layer?.addSublayer(glyph)
        [title, reason, detail, answers].forEach(addSubview)
        answers.isHidden = true
        answers.onAnswer = { [weak self] allow in self?.onAnswer?(allow) }
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        pointerHover = PointerHover(self) { [weak self] hovering in self?.onHover?(hovering) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(title: String, reason: String, detail: String, failed: Bool, quiet: Bool = false) {
        self.title.setString(title)
        self.reason.setString(reason)
        self.detail.setString(detail)
        self.detail.isHidden = detail.isEmpty
        (self.failed, self.quiet) = (failed, quiet)
        glyph.isHidden = quiet
        self.title.font = quiet ? SidebarStyle.subtitleFont : SidebarStyle.titleFont
        tint()
        needsLayout = true
    }

    func tint() {
        let color = failed ? Palette.danger : Palette.attention
        glyph.backgroundColor = (failed ? Palette.danger : Palette.statusAttention).cgColor // the needs-input dot
        title.setColor(quiet ? Palette.textTertiary : Palette.textPrimary)
        reason.setColor(color)
        detail.setColor(Palette.textTertiary)
    }

    /// The whole line takes the click, its labels too, but for its Allow and Deny (`point` is in the
    /// superview's coordinates).
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        if !answers.isHidden {
            let local = answers.convert(point, from: superview)
            for button in [answers.allow, answers.deny] where button.frame.contains(local) { return button }
        }
        return self
    }

    /// Only an answerable line takes the keyboard focus (Tab, Full Keyboard Access): there y allows once and n denies.
    override var acceptsFirstResponder: Bool { onAnswer != nil }
    override var canBecomeKeyView: Bool { onAnswer != nil && !isHiddenOrHasHiddenAncestor }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { showFocus(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { showFocus(false) }
        return resigned
    }

    private func showFocus(_ focused: Bool) {
        performWithTheme {
            layer?.borderColor = Palette.focusRing.cgColor
            layer?.borderWidth = focused ? Metrics.lineWidth(1.5) : 0
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let onAnswer, let key = SidebarAnswerKey(event) else { return super.keyDown(with: event) }
        onAnswer(key.allows)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard onAnswer != nil else { return super.accessibilityCustomActions() }
        return (super.accessibilityCustomActions() ?? []) + [
            NSAccessibilityCustomAction(name: Strings.answerAllowLabel) { [weak self] in self?.onAnswer?(true); return self != nil },
            NSAccessibilityCustomAction(name: Strings.answerDenyLabel) { [weak self] in self?.onAnswer?(false); return self != nil },
        ]
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard onClick != nil else { return } // a footnote with nowhere to go does not press
        layer?.backgroundColor = Palette.badgeFill.cgColor
    }

    override func mouseUp(with event: NSEvent) {
        layer?.backgroundColor = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let inset = SidebarStyle.horizontalInset / 2, side = SidebarStyle.dotSize
        let firstLine = quiet ? bounds.height : SidebarDensityTokens.rowHeight
        let glyphFrame = CGRect(x: inset, y: (firstLine - side) / 2, width: side, height: side)
        let glyphRadius: CGFloat = failed ? 1 : side / 2
        if glyph.frame != glyphFrame || glyph.cornerRadius != glyphRadius {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            if glyph.frame != glyphFrame { glyph.frame = glyphFrame }
            if glyph.cornerRadius != glyphRadius { glyph.cornerRadius = glyphRadius }
            CATransaction.commit()
        }
        let textX = quiet ? inset : glyphFrame.maxX + Metrics.space2
        let r = reason.naturalSize
        place(reason, NSRect(x: bounds.width - inset - ceil(r.width), y: (firstLine - r.height) / 2, width: ceil(r.width), height: r.height))
        // Allow and Deny stand where the reason was, so the line keeps its height.
        let a = NSSize(width: answers.naturalWidth, height: answers.naturalHeight)
        place(answers, NSRect(x: bounds.width - inset - a.width, y: (firstLine - a.height) / 2, width: a.width, height: a.height))
        let trailing = answers.isHidden ? reason.frame.minX : answers.frame.minX
        let t = title.naturalSize
        place(title, NSRect(x: textX, y: (firstLine - t.height) / 2, width: max(0, trailing - Metrics.space2 - textX), height: t.height))
        if !detail.isHidden {
            let d = detail.naturalSize
            place(detail, NSRect(x: textX, y: firstLine - Metrics.space1, width: max(0, bounds.width - inset - textX), height: d.height))
        }
    }
}
