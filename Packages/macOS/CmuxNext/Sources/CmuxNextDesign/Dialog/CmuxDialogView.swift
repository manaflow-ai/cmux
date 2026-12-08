public import AppKit
public import CmuxNextDesignTokens

/// The one cmux dialog card, drawn by AppKit (dialogs are native chrome: plans/cmux-next/language-layers.md).
/// The icon leads at the left (the spec's, else the app's for a cmux dialog; a web page's dialog, which names
/// its origin, never wears the app's icon), and the title, the asking origin, the lines, the fields and the
/// buttons sit in one column beside it, each button with its key on a keycap (Lawrence 2026-11-09).
///
/// It draws one ``CmuxDialogPresentation``: the person's edits and presses go to it, and the values automation
/// sets and the focus moves keys ask come back through ``CmuxDialogRendering``. Keys follow `CmuxDialogKeys`;
/// Tab and Shift-Tab cycle only through the card's own controls.
@MainActor
public final class CmuxDialogView: NSView, CmuxDialogRendering {
    public let dialog: CmuxDialogPresentation
    public var spec: CmuxDialogSpec { dialog.spec }
    private(set) var buttonViews: [CmuxDialogButtonView] = []
    private var inputs: [String: NSControl] = [:]
    /// Text fields, choices, check boxes, then buttons: the focus order.
    var focusables: [NSView] = []
    private let body = NSStackView()
    private let row = NSStackView()
    private(set) var surface: CmuxDialogCardSurface?
    /// A prompt floating over every app (``CmuxFloatingDialogPanel``): the ``SurfaceRole/prompt`` glass, its inks fit
    /// over any app's pixels, and a header that names who asks (the icon small beside the title, the question under
    /// it, a quieter note last; Leo 2026-11-22: "it didn't seem very intentionally designed").
    /// Only while Settings > Experiments > Themed Floating Prompts is on (``DesignSettings/themedPrompts``, off by
    /// default): off, a floating prompt draws as it did before.
    public let overApps: Bool

    /// `overApps`: the card floats over every app (``CmuxFloatingDialogPanel``), not over a cmux window.
    public init(dialog: CmuxDialogPresentation, overApps: Bool = false) {
        self.dialog = dialog
        self.overApps = overApps && !dialog.spec.usesNeutralSheetStyle && DesignSettings.shared.themedPrompts
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
        apply(dialog.values)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityLabel(spec.title)
        setAccessibilityHelp(([spec.origin.map(CmuxDialogStrings.from)].compactMap { $0 } + spec.lines + [spec.info].compactMap { $0 })
            .joined(separator: "\n"))
        setAccessibilityModal(true)
        identifier = NSUserInterfaceItemIdentifier(spec.identifier ?? "cmux.dialog")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    // MARK: Values

    /// The fields as the person sees them now.
    private var shownValues: [String: CmuxDialogValue] {
        var values: [String: CmuxDialogValue] = [:]
        for (id, control) in inputs {
            switch control {
            case let popup as NSPopUpButton: values[id] = .text(popup.selectedItem?.representedObject as? String ?? "")
            case let check as NSButton: values[id] = .bool(check.state == .on)
            case let field as NSTextField: values[id] = .text(field.stringValue)
            default: break
            }
        }
        return values
    }

    /// Shows `values` in the fields (the spec's initial ones, or the ones automation set).
    private func apply(_ values: [String: CmuxDialogValue]) {
        for (id, value) in values {
            switch (inputs[id], value) {
            case (let popup as NSPopUpButton, .text(let text)):
                if let item = popup.itemArray.first(where: { $0.representedObject as? String == text }) { popup.select(item) }
            case (let check as NSButton, .bool(let on)): check.state = on ? .on : .off
            case (let field as NSTextField, .text(let text)): if field.stringValue != text { field.stringValue = text }
            default: break
            }
        }
    }

    /// The person changed a field: the presentation holds what the card shows.
    private func noteEdit() {
        dialog.edited(shownValues)
    }

    @objc private func controlChanged(_ sender: Any?) {
        noteEdit()
    }

    public func dialogValuesChanged(_ dialog: CmuxDialogPresentation) {
        apply(dialog.values)
    }

    public func dialogMoveFocus(_ dialog: CmuxDialogPresentation, backward: Bool) {
        moveFocus(backward: backward)
    }

    // MARK: Keys

    /// Runs `key` against the dialog; true when the dialog used it.
    @discardableResult
    func handle(_ key: CmuxDialogKeys.Key, modifiers: CmuxDialogKeys.Modifiers) -> Bool {
        noteEdit()
        return dialog.handle(key, modifiers: modifiers)
    }

    /// Gives the keyboard to the first text field, else to the card itself: never to a button or check box
    /// the person did not choose, so a key typed on as the dialog opens presses nothing (QA
    /// chrome-parity-v2-1, the paste confirm's Deny). Tab moves onto the first control.
    ///
    /// With in-tree pages the card lays out first: until the window's next layout pass its Auto Layout frame is zero, so
    /// a field inside it has no visible rect, and a window whose gate refuses the keyboard to an unseen view (G1,
    /// `UnseenKeyboardGuard`: a dialog on the cmux window itself with in-tree pages) kept it where the person was, so a
    /// prompt's typed keys missed its field until a click on it. With the mode off the dialog is on its own panel,
    /// which has no gate, and no layout is forced.
    public func focusInitial() {
        if InTreePages.shared.isActive { (superview ?? self).layoutSubtreeIfNeeded() }
        window?.makeFirstResponder(focusables.first { $0 is NSTextField } ?? self)
    }

    /// The index in `focusables` of the control with the keyboard.
    var focusedIndex: Int? {
        guard let responder = window?.firstResponder as? NSView else { return nil }
        return focusables.firstIndex { responder === $0 || responder.isDescendant(of: $0) }
    }

    private func moveFocus(backward: Bool) {
        guard let next = CmuxDialogKeys.focus(after: focusedIndex, count: focusables.count, backward: backward) else { return }
        window?.makeFirstResponder(focusables[next])
    }

    public override var acceptsFirstResponder: Bool { true }

    /// Runs the person's key-down `event` against the dialog (a typed-ahead Return presses nothing); true when used.
    private func handle(_ event: NSEvent) -> Bool {
        noteEdit()
        return dialog.handle(event)
    }

    public override func keyDown(with event: NSEvent) {
        if handle(event) { return }
        super.keyDown(with: event)
    }

    /// Command keys and Return reach the dialog before the window's menus while the keyboard is inside it.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard containsKeyboard, CmuxDialogPresentation.key(event) != nil else { return super.performKeyEquivalent(with: event) }
        return handle(event) || super.performKeyEquivalent(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        handle(.escape, modifiers: [])
    }

    var containsKeyboard: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    /// The drawn button for `id` (a host reads the person's click on it, ``CmuxDialogPersonClick``).
    public func buttonView(_ id: String) -> CmuxDialogButtonView? { buttonViews.first { $0.button.id == id } }

    /// Enables or disables every button (no second answer while one is on its way).
    public func setButtonsEnabled(_ enabled: Bool) {
        for button in buttonViews { button.isEnabled = enabled }
    }

    @objc func pressed(_ sender: CmuxDialogButtonView) {
        noteEdit()
        dialog.press(sender.button.id)
    }

    @objc private func closePressed() {
        if spec.cancelButton != nil {
            handle(.escape, modifiers: [])
        } else {
            (window as? CmuxFloatingDialogPanel)?.hide()
        }
    }

    // MARK: Layout

    /// The icon the card leads with: the spec's, else the app's for a cmux dialog; none for a web page's.
    static func icon(for spec: CmuxDialogSpec) -> NSImage? {
        guard spec.leadsWithIcon else { return nil }
        if let data = spec.icon { return NSImage(data: data) }
        guard spec.origin == nil else { return nil }
        return NSApplication.shared.applicationIconImage
    }

    private func build() {
        // A floating prompt names who asks in its header: the icon small beside the title, the text the card's width.
        let headerIcon = overApps ? Self.icon(for: spec) : nil
        let icon = overApps ? nil : Self.icon(for: spec)
        let padding = CmuxDialogMetrics.cardPadding
        let cardWidth = icon == nil ? CmuxDialogMetrics.width : CmuxDialogMetrics.widthWithIcon
        let contentWidth = cardWidth - padding * 2 - (icon == nil ? 0 : CmuxDialogMetrics.iconSize + CmuxDialogMetrics.iconGap)

        let outer = NSStackView()
        outer.orientation = .horizontal
        outer.alignment = .top
        outer.spacing = CmuxDialogMetrics.iconGap
        outer.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
        outer.translatesAutoresizingMaskIntoConstraints = false
        if let icon {
            let view = NSImageView(image: icon)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setAccessibilityElement(false)
            view.widthAnchor.constraint(equalToConstant: CmuxDialogMetrics.iconSize).isActive = true
            view.heightAnchor.constraint(equalToConstant: CmuxDialogMetrics.iconSize).isActive = true
            outer.addArrangedSubview(view)
        }
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = CmuxDialogMetrics.spacing
        body.translatesAutoresizingMaskIntoConstraints = false
        outer.addArrangedSubview(body)
        body.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true

        let titleFont = Typography.dialogTitle
        let neutralSheet = spec.usesNeutralSheetStyle
        let title: NSView
        if neutralSheet {
            let closeSize: CGFloat = 28
            let words = label(spec.title, font: titleFont, role: .primary, width: contentWidth - closeSize - Metrics.space2)
            words.isSelectable = false
            let close = CmuxDialogHeaderCloseButton(target: self, action: #selector(closePressed))
            let headerRow = NSStackView(views: [words, close])
            headerRow.orientation = .horizontal
            headerRow.alignment = .centerY
            headerRow.spacing = Metrics.space2
            headerRow.translatesAutoresizingMaskIntoConstraints = false
            headerRow.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
            title = headerRow
        } else if let headerIcon {
            title = Self.header(headerIcon, label(spec.title, font: titleFont, role: .primary,
                                                  width: contentWidth - CmuxDialogMetrics.headerIconSize - CmuxDialogMetrics.headerIconGap))
        } else if let info = spec.info {
            // The circle sits right after the title's last word, not at the card's far edge: the title is as wide as
            // its words (up to the room left beside the circle), and the row hugs them.
            let circle = Self.infoCircle(info, font: titleFont)
            let room = contentWidth - circle.fittingSize.width - Metrics.space2
            let natural = ceil((spec.title as NSString).size(withAttributes: [.font: titleFont]).width) + 4
            let words = label(spec.title, font: titleFont, role: .primary, width: min(natural, room))
            let row = NSStackView(views: [words, circle])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = Metrics.space2
            row.translatesAutoresizingMaskIntoConstraints = false
            title = row
        } else {
            title = label(spec.title, font: titleFont, role: .primary, width: contentWidth)
        }
        body.addArrangedSubview(title)
        if neutralSheet {
            let divider = CmuxDialogHairline()
            divider.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
            body.setCustomSpacing(Metrics.space3, after: title)
            body.addArrangedSubview(divider)
        }
        if let origin = spec.origin {
            body.addArrangedSubview(label(CmuxDialogStrings.from(origin), font: Typography.cardBody, role: .secondary, width: contentWidth))
        }
        if !spec.lines.isEmpty {
            let lines = linesView(width: contentWidth)
            // The first line reads as the title's subtitle, close under it.
            if spec.origin == nil { body.setCustomSpacing(overApps ? CmuxDialogMetrics.spacing : CmuxDialogMetrics.subtitleGap, after: title) }
            body.addArrangedSubview(lines)
        }
        // A safe-default dialog puts its check boxes under the buttons, as NSAlert puts its suppression button.
        let safeDefault = spec.layout == .safeDefault
        let trailing = safeDefault ? spec.fields.filter { if case .check = $0 { true } else { false } } : []
        for field in spec.fields where !trailing.contains(field) {
            for view in fieldViews(field, width: contentWidth) { body.addArrangedSubview(view) }
        }
        if let error = spec.error {
            let line = label(error, font: Typography.cardBody, role: .danger, width: contentWidth)
            line.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.error")
            body.addArrangedSubview(line)
        }
        let stacked = spec.layout == .stacked
        for button in spec.buttons {
            let quiet = (safeDefault && button.role == .destructive) || (stacked && button.role == .cancel)
            let view = CmuxDialogButtonView(button, hint: neutralSheet ? nil : dialog.hint(for: button), quiet: quiet,
                                            keycap: !neutralSheet, target: self, action: #selector(pressed(_:)))
            if neutralSheet { view.setButtonHeight(CmuxDialogMetrics.neutralButtonHeight) }
            buttonViews.append(view)
        }
        if neutralSheet, !stacked {
            let divider = CmuxDialogHairline()
            divider.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
            body.setCustomSpacing(CmuxDialogMetrics.buttonsGap, after: body.arrangedSubviews.last ?? title)
            body.addArrangedSubview(divider)
            body.setCustomSpacing(Metrics.space3, after: divider)
        } else {
            body.setCustomSpacing(CmuxDialogMetrics.buttonsGap, after: body.arrangedSubviews.last ?? title)
        }
        if stacked {
            // The default first, the other answers in the spec's order, the cancel answer last (``CmuxDialogSpec/Layout/stacked``).
            let order: (CmuxDialogButtonView) -> Int = { $0.button.role == .default ? 0 : $0.button.role == .cancel ? 2 : 1 }
            let stack = buttonViews.enumerated().sorted { (order($0.element), $0.offset) < (order($1.element), $1.offset) }.map(\.element)
            Self.fillStack(row, stack, width: contentWidth)
            body.addArrangedSubview(row)
            focusables += stack
            chainKeyViews()
            finish(outer: outer, padding: padding, cardWidth: cardWidth, trailing: [])
            return
        }
        let main = buttonViews.filter { !$0.isQuiet }
        if neutralSheet {
            Self.fillNeutralButtonRow(row, main, width: contentWidth)
        } else {
            Self.fillButtonRow(row, main, width: contentWidth)
        }
        body.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        // Tab follows what the person sees: left to right on one line, top to bottom when stacked.
        focusables += row.orientation == .vertical ? main.reversed() : main
        let quiet = buttonViews.filter(\.isQuiet)
        if !quiet.isEmpty {
            let quietRow = Self.quietRow(quiet, width: contentWidth)
            body.setCustomSpacing(Metrics.space2, after: row)
            body.addArrangedSubview(quietRow)
            focusables += quiet
        }
        // The check boxes join the focus order after the buttons, as they show.
        let trailingViews = trailing.flatMap { fieldViews($0, width: contentWidth) }
        chainKeyViews()
        finish(outer: outer, padding: padding, cardWidth: cardWidth, trailing: trailingViews)
    }

    /// Adds `trailing` (a safe-default dialog's check boxes) under the buttons and puts the card on its glass.
    private func finish(outer: NSStackView, padding: CGFloat, cardWidth: CGFloat, trailing: [NSView]) {
        for view in trailing { body.addArrangedSubview(view) }
        // A horizontal stack aligned to the top keeps its top inset but not its bottom one: hold each arranged
        // view above it, or the buttons sit on the card's bottom edge.
        for view in outer.arrangedSubviews {
            view.bottomAnchor.constraint(lessThanOrEqualTo: outer.bottomAnchor, constant: -padding).isActive = true
        }

        let content = NSView()
        content.addSubview(outer)
        // The card keeps the key-window glass while it fades out (debug.dialog_strip).
        let surface = CmuxDialogCardSurface(content: content, activeLook: dialog.activeLook,
                                            usesTransientMaterial: dialog.usesTransientMaterial, overApps: overApps)
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        self.surface = surface
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            outer.topAnchor.constraint(equalTo: content.topAnchor),
            outer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: cardWidth),
            heightAnchor.constraint(equalTo: outer.heightAnchor),
        ])
    }

    /// The lines; a long message (an import preview) scrolls in a box of bounded height, so the buttons stay on screen.
    private func linesView(width: CGFloat) -> NSView {
        // A floating prompt's later lines (a note under the question) are quieter: caption, tertiary.
        let lines = NSStackView(views: spec.lines.enumerated().map { index, line in
            overApps && index > 0
                ? label(line, font: Typography.cardCaption, role: .tertiary, width: width)
                : label(line, font: Typography.cardMessage, role: .secondary, width: width)
        })
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = Metrics.space2
        lines.translatesAutoresizingMaskIntoConstraints = false
        guard spec.lines.count > CmuxDialogMetrics.scrollingLineCount
            || spec.lines.reduce(0, { $0 + $1.count }) > CmuxDialogMetrics.scrollingCharacterCount else { return lines }
        let scroll = OverlayScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = lines
        let clip = scroll.contentView
        let fit = scroll.heightAnchor.constraint(equalTo: lines.heightAnchor)
        fit.priority = .defaultHigh
        NSLayoutConstraint.activate([
            lines.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            lines.topAnchor.constraint(equalTo: clip.topAnchor),
            lines.widthAnchor.constraint(equalToConstant: width),
            scroll.widthAnchor.constraint(equalToConstant: width),
            scroll.heightAnchor.constraint(lessThanOrEqualToConstant: Self.cutHeight(Typography.cardMessage, spacing: lines.spacing)),
            fit,
        ])
        return scroll
    }

    /// The scrolling box's height: at most ``CmuxDialogMetrics/linesMaxHeight``, ending halfway through a line, so the
    /// person sees the message goes on (a box that ends on a line's edge reads as the whole list, with no scroller
    /// shown until they scroll).
    private static func cutHeight(_ font: NSFont, spacing: CGFloat) -> CGFloat {
        let line = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let pitch = line + spacing
        let whole = max(floor((CmuxDialogMetrics.linesMaxHeight - line / 2) / pitch), 1)
        return whole * pitch + line / 2
    }

    /// The buttons on one line, right-aligned, when they fit in `width`; else stacked, each `width` wide and the
    /// default on top, as NSAlert stacks buttons that do not fit (a long locale).
    private static func fillButtonRow(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = buttons.reduce(0) { $0 + $1.intrinsicContentSize.width }
            + row.spacing * CGFloat(max(buttons.count - 1, 0))
        guard needed > width else {
            row.orientation = .horizontal
            row.addArrangedSubview(NSView())
            for button in buttons { row.addArrangedSubview(button) }
            return
        }
        row.orientation = .vertical
        row.alignment = .leading
        // The spec draws the primary button last (rightmost); stacked, it goes first (top).
        for button in buttons.reversed() {
            row.addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
    }

    /// Settings Phase 1 sheet footer: secondary/cancel actions at the leading edge, the default action at the
    /// trailing edge when they fit in `width`; falls back to stacked full-width buttons in long locales.
    private static func fillNeutralButtonRow(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = buttons.reduce(0) { $0 + $1.intrinsicContentSize.width }
            + row.spacing * CGFloat(max(buttons.count - 1, 0))
        guard needed <= width else {
            row.orientation = .vertical
            row.alignment = .leading
            for button in buttons.reversed() {
                row.addArrangedSubview(button)
                button.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            return
        }
        row.orientation = .horizontal
        let leading = buttons.filter { $0.button.role != .default }
        let trailing = buttons.filter { $0.button.role == .default }
        for button in leading { row.addArrangedSubview(button) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)
        for button in trailing { row.addArrangedSubview(button) }
    }

    /// A stacked dialog's buttons (``CmuxDialogSpec/Layout/stacked``): one under another, each `width` wide.
    private static func fillStack(_ row: NSStackView, _ buttons: [CmuxDialogButtonView], width: CGFloat) {
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = Metrics.space2
        for button in buttons {
            row.addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    /// A safe-default dialog's destructive choices: quiet text buttons, leading, on one line when they fit in
    /// `width`, else one under another; never the card's width (they are not the answer to reach for).
    private static func quietRow(_ buttons: [CmuxDialogButtonView], width: CGFloat) -> NSStackView {
        let row = NSStackView(views: buttons)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = Metrics.space2
        let needed = buttons.reduce(0) { $0 + $1.intrinsicContentSize.width } + row.spacing * CGFloat(max(buttons.count - 1, 0))
        row.orientation = needed > width ? .vertical : .horizontal
        row.alignment = row.orientation == .vertical ? .leading : .centerY
        return row
    }

    /// Tab order closes on itself: the last control's next is the first.
    private func chainKeyViews() {
        for (index, view) in focusables.enumerated() {
            view.nextKeyView = focusables[(index + 1) % focusables.count]
        }
    }

    enum TextRole { case primary, secondary, tertiary, danger }

    /// A floating prompt's header: the icon small, centered on the title beside it.
    private static func header(_ icon: NSImage, _ title: NSView) -> NSStackView {
        let view = NSImageView(image: icon)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setAccessibilityElement(false)
        view.widthAnchor.constraint(equalToConstant: CmuxDialogMetrics.headerIconSize).isActive = true
        view.heightAnchor.constraint(equalToConstant: CmuxDialogMetrics.headerIconSize).isActive = true
        let row = NSStackView(views: [view, title])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = CmuxDialogMetrics.headerIconGap
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    /// The title's info circle: the card's ``CmuxDialogSpec/info`` in the themed tooltip on hover, in the
    /// secondary ink, as tall as the title's capitals.
    static func infoCircle(_ info: String, font: NSFont) -> ThemedImageView {
        let config = NSImage.SymbolConfiguration(pointSize: font.pointSize * 0.85, weight: .regular)
        let image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: info)?.withSymbolConfiguration(config)
        let view = ThemedImageView(image: image ?? NSImage())
        view.themeTint = { Palette.sheetText(.secondary) }
        view.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.info")
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        view.themedToolTip = info
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel(info)
        return view
    }

    /// A themed label: it re-reads its ink in the scope it draws in (on joining a window and on every theme
    /// change), never the scope it was built in.
    func label(_ text: String, font: NSFont, role: TextRole, width: CGFloat) -> ThemedLabel {
        let label = ThemedLabel(wrappingLabelWithString: text)
        label.font = font
        label.preferredMaxLayoutWidth = width
        label.isSelectable = true
        label.focusRingType = .none
        // Fitted to the dialog's glass card, as its buttons are (GlassTextEveryThemeTests).
        // A floating prompt's inks are fit over any app under it (``SurfaceRole/prompt``).
        let text: (ThemeInk) -> NSColor = overApps ? Palette.promptText : Palette.sheetText
        let overApps = self.overApps
        switch role {
        case .primary: label.themeColor = { text(.primary) }
        case .secondary: label.themeColor = { text(.secondary) }
        case .tertiary: label.themeColor = { text(.tertiary) }
        // The quiet destructive button's ink: the danger color fit to 4.5:1 on the card.
        case .danger: label.themeColor = { Self.dangerInk(overApps: overApps) }
        }
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        return label
    }

    private func fieldViews(_ field: CmuxDialogField, width: CGFloat) -> [NSView] {
        switch field {
        case .text(let id, let caption, let initial, let placeholder, let secure):
            let input: NSTextField = secure ? ThemedSecureTextField(string: initial) : ThemedTextField(string: initial)
            input.font = Typography.cardMessage
            input.placeholderString = placeholder
            input.delegate = self
            input.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.field.\(id)")
            input.setAccessibilityLabel(caption ?? placeholder ?? spec.title)
            register(input, id: id)
            let box: NSView = spec.usesNeutralSheetStyle
                ? CmuxDialogFieldBox(field: input, height: CmuxDialogMetrics.neutralFieldHeight)
                : ThemedFieldBox(field: input, height: CmuxDialogMetrics.fieldHeight)
            box.widthAnchor.constraint(equalToConstant: width).isActive = true
            return captioned(caption, box, width: width)
        case .choice(let id, let caption, let options, _):
            let popup = ThemedPopUpButton(frame: .zero, pullsDown: false)
            if spec.usesNeutralSheetStyle {
                popup.controlSize = .large
                popup.font = Typography.cardMessage
            }
            // A disabled option lists greyed out and is never the selection.
            popup.autoenablesItems = false
            for option in options {
                popup.addItem(withTitle: option.label)
                popup.lastItem?.representedObject = option.value
                popup.lastItem?.isEnabled = option.isEnabled
            }
            popup.target = self
            popup.action = #selector(controlChanged(_:))
            popup.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.field.\(id)")
            popup.setAccessibilityLabel(caption ?? spec.title)
            popup.translatesAutoresizingMaskIntoConstraints = false
            popup.widthAnchor.constraint(equalToConstant: width).isActive = true
            register(popup, id: id)
            return captioned(caption, popup, width: width)
        case .check(let id, let title, _):
            let check = ThemedCheckbox(checkboxWithTitle: title, target: self, action: #selector(controlChanged(_:)))
            check.font = Typography.cardMessage
            check.identifier = NSUserInterfaceItemIdentifier("cmux.dialog.field.\(id)")
            register(check, id: id)
            return [check]
        case .preview, .code, .copyLine, .pairingCode, .progress, .note, .steps:
            return readOnlyFieldViews(field, width: width)
        }
    }

    /// The danger ink as the quiet destructive button draws it: fit to 4.5:1 on the card. Call in the theme scope.
    static func dangerInk(overApps: Bool = false) -> NSColor {
        let tokens = ThemeContext.active ?? ThemeScope.app.tokens
        let lift = ChromeTunables.opaqueOverlayLift.value
        let card = overApps ? CmuxDialogButtonLook.promptCardSurfaces(tokens, lift: lift) : CmuxDialogButtonLook.cardSurfaces(tokens, lift: lift)
        return CmuxDialogButtonLook(role: .destructive, tokens: tokens, quiet: true, card: card).title.nsColor
    }

    private func register(_ control: NSControl, id: String) {
        inputs[id] = control
        focusables.append(control)
    }

    func captioned(_ caption: String?, _ view: NSView, width: CGFloat) -> [NSView] {
        guard let caption else { return [view] }
        if spec.usesNeutralSheetStyle {
            let heading = label(caption, font: Typography.cardButton, role: .primary, width: width)
            heading.isSelectable = false
            let group = NSStackView(views: [heading, view])
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = Metrics.space2
            group.translatesAutoresizingMaskIntoConstraints = false
            return [group]
        }
        return [label(caption, font: Typography.cardBody, role: .secondary, width: width), view]
    }
}

extension CmuxDialogView: NSTextFieldDelegate {
    public func controlTextDidChange(_ notification: Notification) {
        noteEdit()
    }

    /// Return, Escape and Tab inside a text field follow the dialog keys.
    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // A Return typed before the dialog showed presses nothing (#74398).
        if selector == #selector(NSResponder.insertNewline(_:)), let event = NSApp.currentEvent, dialog.isTypedAheadReturn(event) { return true }
        return switch selector {
        case #selector(NSResponder.insertNewline(_:)): handle(.return, modifiers: [])
        case #selector(NSResponder.cancelOperation(_:)): handle(.escape, modifiers: [])
        case #selector(NSResponder.insertTab(_:)): handle(.tab, modifiers: [])
        case #selector(NSResponder.insertBacktab(_:)): handle(.tab, modifiers: .shift)
        default: false
        }
    }
}
