import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups
import CmuxVisibleRows

extension SessionInfoLineView {
    func rebuild() {
        let colors = ink.colors
        installGlyph()
        title.stringValue = line.title
        title.font = line.font
        title.lineBreakMode = .byTruncatingTail
        title.textColor = switch line.titleInk {
        case .primary: colors.primary
        case .secondary: colors.secondary
        case .danger: colors.danger
        }
        if let text = line.detail { detail = Self.label(text, font: Typography.body, color: colors.tertiary) }
        if let text = line.subtitle ?? line.progress {
            let label = Self.label(text, font: Typography.caption, color: colors.secondary)
            label.wraps = true
            label.maximumNumberOfLines = 2
            label.truncatesLastVisibleLine = true
            subtitle = label
        }
        if let text = line.trailing {
            let font = line.kind == .row ? NSFont.monospacedDigitSystemFont(ofSize: Typography.caption.pointSize, weight: .regular) : Typography.caption
            trailing = Self.label(text, font: font, color: colors.tone(line.trailingTone))
        }
        if let unfolded = line.unfolded {
            chevron = Self.image(unfolded ? "chevron.down" : "chevron.right", font: Typography.caption, tint: colors.secondary)
        }
        if let values = line.segments, !values.isEmpty { segmentedMeter = SessionInfoSegmentsView(values: values, colors: colors) }
        else if let value = line.meter { meter = SessionInfoMeterView(value: value, colors: colors) }
        if let marks = line.marks, !marks.isEmpty { marksView = SessionInfoMarksView(tones: marks, colors: colors) }
        if let toggle = line.toggle {
            let control = NSSwitch()
            // The row's size, as the web panel's 36x20 switch: never the regular switch, which
            // overflows a 28 row.
            control.controlSize = .small
            control.state = toggle ? .on : .off
            control.target = self
            control.action = #selector(toggleChanged(_:))
            control.setAccessibilityHelp(line.help) // beside its title: no tooltip (a1315's cut 2: a control that shows its own text has no tooltip)
            self.toggle = control
        }
        if !line.menu.isEmpty {
            menuButton = SessionInfoButtonView(button: .init(label: line.menuLabel ?? line.title, symbol: "ellipsis", action: "__menu__", disabled: false), ink: ink)
            menuButton?.onPress = { [weak self] in self?.showMenu() }
        }
        if line.reorderable {
            let grip = SessionInfoGripView(rest: colors.secondary, lit: colors.primary)
            grip.themedToolTip = line.reorderLabel ?? line.title
            self.grip = grip
        }
        buttons = line.buttons.map { SessionInfoButtonView(button: $0, ink: ink) }
        for view in [glyph, grip, title, detail, subtitle, trailing, chevron, meter, segmentedMeter, marksView, toggle, menuButton].compactMap({ $0 }) + buttons { addSubview(view) }
        // A row has no tooltip (a1315's cut 3); VoiceOver hears what one said.
        let help = [line.help, line.hover?.title, line.hover?.detail].compactMap { $0 }.joined(separator: ". ")
        setAccessibilityHelp(help.isEmpty ? nil : help)
        setAccessibilityElement(true)
        setAccessibilityLabel([line.title, line.detail, line.subtitle ?? line.progress, line.trailing].compactMap { $0 }.joined(separator: ", "))
        setAccessibilityRole(line.action != nil ? .button : .staticText)
        if let unfolded = line.unfolded { setAccessibilityExpanded(unfolded) }
    }

    /// Where the line's columns land in its own coordinates, for the grid tests: its icon, its
    /// title, its trailing value and its switch.
    var columns: (icon: CGRect?, title: CGRect, trailing: CGRect?, toggle: NSSwitch?) {
        (glyph?.frame, title.frame, trailing?.frame, toggle)
    }

    /// Whether a page refresh changes this row or its theme; handler closures are stable for the
    /// mounted panel and do not participate in equality.

    func installGlyph() {
        glyph?.removeFromSuperview()
        glyph = nil
        let colors = ink.colors
        let identity = colors.identity(line.identityTone)
        if line.working {
            let spinner = StatusIndicatorView.spinner()
            spinner.spinnerColor = identity
            spinner.spin(true)
            glyph = spinner
        } else if let wave = line.wave {
            glyph = SessionInfoWaveView(wave: wave, color: identity ?? colors.secondary)
        } else if let harness = line.harness {
            glyph = Self.image(HarnessSymbolImages.isSymbolName(harness) ? harness : "person.crop.circle", font: Typography.body, tint: identity ?? colors.secondary)
        } else if line.symbol == "terminal.prompt" {
            let prompt = ChromeLabel(labelWithString: ">_")
            prompt.font = Typography.caption
            prompt.textColor = colors.secondary
            prompt.alignment = .center
            glyph = prompt
        } else if line.spins {
            let spinner = StatusIndicatorView.spinner()
            spinner.spin(true)
            glyph = spinner
        } else if let symbol = line.symbol {
            let font = line.discloses ? Typography.caption : Typography.body
            glyph = Self.image(symbol, font: font, tint: identity ?? colors.symbol(line.symbolColor, fallback: line.titleInk == .danger ? colors.danger : colors.secondary))
        }
        if let glyph { addSubview(glyph) }
    }

    static func label(_ text: String, font: NSFont, color: NSColor) -> ChromeLabel {
        let label = ChromeLabel(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    /// `symbol` is an SF Symbol, or `cmux:` and a pack icon name (Changes' `cmux:git.pullrequest.merged`),
    /// which draws the pack's own glyph at the web rows' size (1.2 x the label, design/icons "Sizes").
    static func image(_ symbol: String, font: NSFont, tint: NSColor) -> NSImageView {
        let view = NSImageView()
        if let icon = packIcon(symbol, font: font) {
            view.image = icon
        } else {
            view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .regular))
        }
        view.contentTintColor = tint
        view.imageScaling = .scaleProportionallyDown
        return view
    }

    static let packPrefix = "cmux:"

    /// The pack's template image for a `cmux:` name the pack has; nil for an SF Symbol name.
    static func packIcon(_ symbol: String, font: NSFont) -> NSImage? {
        guard symbol.hasPrefix(packPrefix) else { return nil }
        let icon = IconName(String(symbol.dropFirst(packPrefix.count)))
        guard IconPack.bundled.drawing(for: icon) != nil else { return nil }
        return NSImage.icon(icon, size: (font.pointSize * 1.2).rounded())
    }

    var lead: CGFloat { CGFloat(line.indent) * SessionInfoMetrics.indent + SessionInfoMetrics.inset - SessionInfoMetrics.edge }
    /// The title column: the same for a line with an icon and one without, so headers and rows
    /// start their titles on one line. The grip takes no room of its own (it sits in the gutter left of
    /// the line's first mark).
    var textX: CGFloat { lead + SessionInfoMetrics.iconBox + LayoutGrid.gap }
    /// The six-dot grip shows on hover and while it drags; at rest the line draws no glyph for it.
    var showsGrip: Bool { grip != nil && (hovered || isDragging) }
    /// A foldable header's chevron, after its title, shows on hover and keyboard focus.
    var showsChevron: Bool { chevron != nil && (hovered || focused) }
    /// The line's first mark: its icon's box when it has one, else its title.
    var firstMarkX: CGFloat { glyph != nil ? lead : textX }

    /// Where a press grabs the grip, and the box that lights under the pointer: the gutter left of the
    /// line's first mark (its icon, else its title), as the web panel's `.acpmux-session-info-section__handle`
    /// (Lawrence, 2026-11-15: "move the grabber dots to left, we have space on the left of the text"). Where
    /// there is room (a header with no icon) the dots end one grid gap before the title; a line with an icon
    /// centres them in its lead inset. The box never covers the first mark nor runs past the line's left
    /// end, and the trailing column (count, meter, controls) keeps its place at rest and under the pointer
    /// (Leo, 2026-11-07: "simply don't highlight and have a thing you can click").
    var gripHitRect: CGRect? {
        guard grip != nil else { return nil }
        let pill = min(LayoutGrid.pill, bounds.height)
        let dots = SessionInfoGripView.size.width
        let mark = firstMarkX
        let midX = mark >= dots + 2 * LayoutGrid.gap ? mark - LayoutGrid.gap - dots / 2 : mark / 2
        let half = (LayoutGrid.iconBox - LayoutGrid.base) / 2
        let minX = max(0, midX - half), maxX = min(mark, midX + half)
        // Centred on the drawn grip, which sits on the title's line: a row whose subtitle wraps puts its
        // title, and so its grip, above the row's middle, and the box must still hold every dot.
        let midY = gripMidY ?? bounds.midY
        let y = max(0, min(midY - pill / 2, bounds.height - pill))
        return CGRect(x: minX, y: y, width: maxX - minX, height: pill)
    }

    /// The grip's own box is lit (the pointer is on it, or it drags).
    var gripLit: Bool { gripFill.backgroundColor != nil }

    /// What the line shows in its trailing column, past its title: the count, the marks and a header's
    /// meter (a row's meter runs under its title, so it stays).
    var trailingMeta: [NSView] {
        var views: [NSView] = [trailing, marksView].compactMap { $0 }
        if line.kind == .header { views += [meter, segmentedMeter].compactMap { $0 } }
        return views
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        var height = title.naturalSize.height
        if let subtitle { height += 1 + subtitle.size(forWidth: max(1, textWidth(width))).height }
        if meter != nil || segmentedMeter != nil { height += 6 }
        return Self.rowHeight(content: height)
    }

    /// A line's height for content `height` tall: a one-line row is the grid's 28; a taller one grows
    /// by whole 4 pt steps.
    static func rowHeight(content height: CGFloat) -> CGFloat {
        max(SessionInfoMetrics.rowHeight, ((height + 12) / LayoutGrid.base).rounded(.up) * LayoutGrid.base)
    }

    func trailingWidth(_ width: CGFloat) -> CGFloat {
        var used: CGFloat = 0
        for button in buttons { used += button.naturalWidth + 2 }
        if let toggle { used += toggle.intrinsicContentSize.width + 6 }
        if let menuButton { used += menuButton.naturalWidth + 2 }
        if let trailing { used += min(trailing.naturalSize.width, width / 2) + 6 }
        if line.kind == .header, meter != nil || segmentedMeter != nil { used += 36 + 6 }
        return used
    }

    func textWidth(_ width: CGFloat) -> CGFloat {
        max(0, width - textX - SessionInfoMetrics.trail - trailingWidth(width))
    }

    func layoutLineSubviews() {
        super.layout()
        let width = bounds.width, height = bounds.height
        var x = width - SessionInfoMetrics.trail
        for button in buttons.reversed() {
            let size = CGSize(width: button.naturalWidth, height: 18)
            x -= size.width
            button.frame = CGRect(x: x, y: (height - size.height) / 2, width: size.width, height: size.height)
            x -= 2
        }
        if let menuButton {
            let w = menuButton.naturalWidth
            x -= w
            menuButton.frame = CGRect(x: x, y: (height - 18) / 2, width: w, height: 18)
            x -= 2
        }
        if let marksView {
            let w: CGFloat = CGFloat(marksView.count) * 8
            x -= w
            marksView.frame = CGRect(x: x, y: (height - 6) / 2, width: w, height: 6)
            x -= 6
        }
        if let toggle {
            let size = toggle.intrinsicContentSize
            x -= size.width
            toggle.frame = CGRect(x: x, y: (height - size.height) / 2, width: size.width, height: size.height)
            x -= 6
        }
        if line.kind == .header, let meter {
            x -= 36
            meter.frame = CGRect(x: x, y: (height - 3) / 2, width: 36, height: 3)
            x -= 6
        }
        if line.kind == .header, let segmentedMeter {
            x -= 36
            segmentedMeter.frame = CGRect(x: x, y: (height - 3) / 2, width: 36, height: 3)
            x -= 6
        }
        if let trailing {
            let size = trailing.naturalSize
            let w = min(size.width, width / 2)
            x -= w
            trailing.frame = CGRect(x: x, y: (height - size.height) / 2, width: w, height: size.height)
            x -= 6
        }
        let textRight = x
        let textWidth = max(0, textRight - textX)
        let titleSize = title.naturalSize
        let subtitleHeight = subtitle.map { $0.size(forWidth: max(1, textWidth)).height } ?? 0
        let block = titleSize.height + (subtitle != nil ? 1 + subtitleHeight : 0) + (line.kind == .row && (meter != nil || segmentedMeter != nil) ? 6 : 0)
        var y = (height - block) / 2
        // The chevron sits one grid gap after the title in a 16pt icon box (the web panel's
        // `.acpmux-session-info-section__fold`). Its room comes off the title's whether or not it
        // shows, so it never runs into the meta or the meter and the title never moves on hover.
        let chevronWidth: CGFloat = chevron != nil ? LayoutGrid.gap + LayoutGrid.iconBox : 0
        let titleWidth = max(0, min(titleSize.width, textWidth - chevronWidth))
        title.frame = CGRect(x: textX, y: y, width: titleWidth, height: titleSize.height)
        var after = textX + titleWidth
        if let chevron {
            chevron.frame = CGRect(x: after + LayoutGrid.gap, y: y + (titleSize.height - LayoutGrid.iconBox) / 2,
                                   width: LayoutGrid.iconBox, height: LayoutGrid.iconBox)
            after += chevronWidth
        }
        if let detail {
            let w = max(0, min(detail.naturalSize.width, textRight - after - 4))
            detail.frame = CGRect(x: after + 4, y: y, width: w, height: titleSize.height)
        }
        if let glyph {
            // Every leading mark centers in the one icon box: a spinner or a chevron at the small
            // glyph size, the wave at its dots' width, any other icon filling the box.
            let box = SessionInfoMetrics.iconBox
            let side: CGFloat = line.working || line.spins || line.discloses ? SessionInfoMetrics.glyph : box
            let inkWidth: CGFloat = line.wave != nil && !line.working ? 14 : side
            glyph.frame = CGRect(x: lead + (box - inkWidth) / 2, y: y + (titleSize.height - side) / 2, width: inkWidth, height: side)
        }
        if let grip, let hit = gripHitRect {
            // Six dots, 6 by 14, centred in the grip's box on the title's line.
            let size = SessionInfoGripView.size
            grip.frame = CGRect(x: hit.midX - size.width / 2, y: y + (titleSize.height - size.height) / 2,
                                width: size.width, height: size.height)
        }
        gripMidY = grip?.frame.midY
        gripFill.frame = gripHitRect ?? .zero
        y += titleSize.height
        if let subtitle {
            subtitle.frame = CGRect(x: textX, y: y + 1, width: textWidth, height: subtitleHeight)
            y += 1 + subtitleHeight
        }
        if line.kind == .row, let meter { meter.frame = CGRect(x: textX, y: y + 3, width: textWidth, height: 3) }
        if line.kind == .row, let segmentedMeter { segmentedMeter.frame = CGRect(x: textX, y: y + 3, width: textWidth, height: 3) }
    }

    /// Runs the line's action; false when it has none.
    @objc func toggleChanged(_ sender: NSSwitch) {
        guard let action = line.action else { return }
        ink.act(action, ink.rect(self))
        ink.flush()
    }

    func showMenu() {
        guard !line.menu.isEmpty else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in line.menu {
            // The row runs the line's own session-info action, the one its buttons run (`ink.act`).
            let action = item.action
            let menuItem = AgentPaneMenuAction.item(item.label, symbol: item.symbol ?? "") { [weak self] in self?.runMenuAction(action) }
            menuItem.image = item.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: item.label) }
            menuItem.isEnabled = item.disabled != true
            menu.addItem(menuItem)
        }
        menu.delegate = self
        isMenuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.maxX - 2, y: bounds.minY), in: self)
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        ink.flush()
    }

    func runMenuAction(_ action: String) {
        ink.act(action, ink.rect(self))
        ink.flush()
    }

    @discardableResult func press() -> Bool {
        guard let action = line.action else { return false }
        ink.act(action, ink.rect(self))
        return true
    }

    /// Only a row lights. A section's header is plain text on the glass, never a fill, hovered or not
    /// (Leo, 2026-11-02: "we still have an asinine background").
    func paint() {
        layer?.backgroundColor = hovered && line.action != nil && line.kind != .header ? ink.colors.hover.cgColor : nil
        grip?.isHidden = !showsGrip
        grip?.lit = isDragging
        // Only the grip's own box lights under the pointer (the web handle's :hover), never the head.
        gripFill.backgroundColor = showsGrip && (gripHovered || isDragging) ? ink.colors.hover.cgColor : nil
        chevron?.isHidden = !showsChevron
        window?.invalidateCursorRects(for: self)
    }
}
