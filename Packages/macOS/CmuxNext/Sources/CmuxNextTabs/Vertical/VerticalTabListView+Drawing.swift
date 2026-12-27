import AppKit
import CmuxNextDesign
import CmuxNextIcons

// Drawing the rows: one pass over the layout, every color resolved in the list's theme scope, so a
// theme change only needs a redraw. No animation: a change shows in the next frame.
extension VerticalTabListView {
    typealias Row = VerticalTabListLayout.Row

    override func draw(_ dirtyRect: NSRect) {
        performWithTheme {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            let pass = VerticalTabDrawPass(ctx: ctx, tokens: themeTokens, scale: scale)
            if isHoverExpanded {
                // Widened over the content: an opaque panel, as the strip's own background.
                ctx.setFillColor(Palette.windowBackground.cgColor); ctx.fill(bounds)
                ctx.setFillColor(pass.separatorCG); ctx.fill(CGRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height))
            }
            let visible = CGRect(x: 0, y: scrollOffset, width: bounds.width, height: bounds.height)
            // A group with no color: one neutral pane behind its header and tabs, with a hairline rim and no hue
            // (Leo 2026-11-05: "at least slightly distinguishing from, like, literally depicting it as if it were
            // unhovered"), as the sidebar's no-color group and the strip's band draw it. Under every row, so hover and
            // selection draw over it.
            let look = VerticalNoColorGroupLook.tunable.value
            if look != .plain {
                let stepCG = Palette.sidebarStep.cgColor
                let rimCG = look == .rimmed ? FloatingGlassStyle.group.look(isDark: pass.tokens.isDark).rimTop.nsColor.cgColor : nil
                let inset = 0.5 / pass.scale
                for pane in listLayout.groupPanes where pane.frame.intersects(visible) {
                    guard model.group(pane.group)?.tint.isNone == true else { continue }
                    let rect = viewRect(pane.frame)
                    VerticalTabDrawCache.fillRoundedRect(ctx, rect, radius: metrics.cornerRadius, color: stepCG)
                    if let rimCG {
                        // The `group` surface role's rim, a hairline inset half a pixel so it stays inside the pane.
                        VerticalTabDrawCache.strokeRoundedRect(ctx, rect.insetBy(dx: inset, dy: inset),
                                                               radius: metrics.cornerRadius - inset, lineWidth: 1 / pass.scale, color: rimCG)
                    }
                }
            }
            for line in listLayout.groupLines where line.frame.intersects(visible) {
                guard let group = model.group(line.group) else { continue }
                VerticalTabDrawCache.fillRoundedRect(ctx, viewRect(line.frame), radius: line.frame.width / 2,
                                                     color: group.tint.headerFill.cgColor)
            }
            let rows = listLayout.rows
            var low = 0, high = rows.count
            while low < high { let mid = (low + high) >> 1; if rows[mid].frame.maxY + 1 < visible.minY { low = mid + 1 } else { high = mid } }
            for row in rows[low...] {
                if row.frame.minY - 1 > visible.maxY { break }
                if row.frame.insetBy(dx: 0, dy: -1).intersects(visible) { drawRow(row, pass: pass) }
            }
            if let drag, drag.isActive, let slot = drag.slot {
                let mark = viewRect(slot.indicator)
                VerticalTabDrawCache.fillRoundedRect(ctx, mark, radius: min(mark.width, mark.height) / 2, color: Palette.accent.cgColor)
            }
        }
    }

    private func drawRow(_ row: Row, pass: VerticalTabDrawPass) {
        switch row.kind {
        case .pinned(let id), .tab(let id):
            if let item = model.tab(id) { drawTab(item, row: row, pass: pass) }
        case .groupHeader(let id):
            if let group = model.group(id) { drawGroupHeader(group, row: row, pass: pass) }
        case .separator:
            pass.ctx.setFillColor(pass.separatorCG)
            let frame = viewRect(row.frame)
            pass.ctx.fill(CGRect(x: frame.minX + metrics.padding / 2, y: frame.midY.rounded(.down),
                                 width: max(0, frame.width - metrics.padding), height: 1 / pass.scale))
        case .newTab:
            drawNewTab(row, pass: pass)
        }
    }

    var scale: CGFloat { window?.backingScaleFactor ?? 2 }

    // MARK: Tabs

    /// Fill behind a tab: the selection, the lighter fill of the other selected tabs, or hover.
    private func fill(for item: TabItem, hovered: Bool, pass: VerticalTabDrawPass) -> NSColor? {
        if item.id == model.selectedID { return pass.selectionFill }
        if model.multiSelection.isMultiple, model.multiSelection.contains(item.id) { return pass.secondarySelectionFill }
        return hovered && pass.showsHover ? pass.hoverFill : nil
    }

    private func drawTab(_ item: TabItem, row: Row, pass: VerticalTabDrawPass) {
        let frame = viewRect(row.frame), isHovered = hovered == row.kind
        let alpha: CGFloat = (drag?.isActive == true && drag?.id == item.id) ? 0.45 : 1
        if let fill = fill(for: item, hovered: isHovered, pass: pass) {
            let color = alpha < 1 ? fill.withAlphaComponent(fill.alphaComponent * alpha).cgColor : fill.cgColor
            VerticalTabDrawCache.fillRoundedRect(pass.ctx, frame, radius: metrics.cornerRadius, color: color)
        }
        let selected = item.id == model.selectedID
        drawGlass(item, in: frame, selected: selected, hovered: isHovered, alpha: alpha,
                  ctx: pass.ctx, tokens: pass.tokens, dividerThickness: pass.dividerThickness)
        let text = selected ? pass.textPrimary : pass.textSecondary
        let tile: Bool = if case .pinned = row.kind { true } else { false }
        let iconOnly = tile || !showsTitles, size = metrics.iconSize
        let iconX = iconOnly ? frame.midX - size / 2 : frame.minX + metrics.padding
        let iconFrame = CGRect(x: pass.pixel(iconX), y: pass.pixel(frame.midY - size / 2), width: size, height: size)
        // A colored tab says its color with its glass tint, so its icon keeps the row's own ink.
        drawIcon(item, in: iconFrame, tint: text, alpha: alpha, pass: pass)
        let closeContent = closeFrame(row, buttonSize: pass.closeButtonSize), close = closeContent.map(viewRect)
        // The hovered close replaces the status. Rows without a close keep their mark in place.
        if !(isHovered && close != nil), let badge = badgeColor(item) {
            let dot = metrics.iconSize * 0.4
            let place = iconOnly || close != nil
                ? CGRect(x: iconFrame.maxX - dot * 0.6, y: iconFrame.minY - dot * 0.4, width: dot, height: dot)
                : CGRect(x: frame.maxX - metrics.padding - dot, y: frame.midY - dot / 2, width: dot, height: dot)
            pass.ctx.setFillColor(badge.cgColor); pass.ctx.fillEllipse(in: place)
        }
        guard !iconOnly else { return }
        var titleEnd = frame.maxX - metrics.padding
        if let close {
            drawClose(in: close, hovered: hoveredClose == item.id, pressed: press?.target == .close(item.id), pass: pass)
            titleEnd = close.minX - Metrics.space1
        }
        if let audio = audioFrame(row, closeRect: closeContent, buttonSize: pass.closeButtonSize).map(viewRect),
           let sound = item.audio {
            let name: IconName = sound == .muted ? .browserTabMuted : .browserTabAudio
            let hot = hoveredAudio == item.id
            if hot, let fill = ChromeHover.fillColor(.init(hovering: true, pressed: press?.target == .audio(item.id))) {
                VerticalTabDrawCache.fillRoundedRect(pass.ctx, audio, radius: audio.height / 2, color: fill.cgColor)
            }
            let glyph = TabCell.audioIconSize
            if let image = TabPackIconCache.shared.image(name: name, tint: hot ? pass.textPrimary : pass.textSecondary, size: glyph, scale: pass.scale) {
                VerticalTabDrawCache.drawImage(image, in: CGRect(x: audio.midX - glyph / 2, y: audio.midY - glyph / 2, width: glyph, height: glyph), alpha: alpha, ctx: pass.ctx)
            }
            titleEnd = audio.minX - Metrics.space1
        }
        let titleX = iconFrame.maxX + pass.iconTitleSpacing
        let title = item.title.isEmpty ? Strings.untitled : item.title
        let titleColor = alpha < 1 ? text.withAlphaComponent(alpha).cgColor : text.cgColor
        drawCache.drawTitle(title, font: selected ? pass.bodyEmphasized : pass.bodyFont,
                            lineHeight: selected ? pass.emphasizedLineHeight : pass.bodyLineHeight,
                            baselineOffset: selected ? pass.emphasizedBaselineOffset : pass.bodyBaselineOffset,
                            color: titleColor,
                            in: CGRect(x: titleX, y: frame.minY, width: max(0, titleEnd - titleX), height: frame.height), pass: pass)
    }

    /// theme-scoped, as `TabCell.badgeColor`.
    private func badgeColor(_ item: TabItem) -> NSColor? {
        switch item.status {
        case .needsInput: Palette.statusAttention
        case .success: Palette.success
        case .failure: Palette.danger
        case .none: item.isUnread ? Palette.notificationBlue : nil
        }
    }

    /// The tab's icon, as the strip's cell draws it (`TabCell.iconImage`): a pinned tab with no icon
    /// shows a pin, a hibernated tab's icon shrinks inside a ring.
    private func drawIcon(_ item: TabItem, in frame: CGRect, tint: NSColor, alpha: CGFloat, pass: VerticalTabDrawPass) {
        let image: CGImage? = switch item.icon {
        case .none where item.isPinned:
            TabPackIconCache.shared.image(name: .statePinned, tint: tint, size: frame.width, scale: pass.scale)
                ?? TabSymbolCache.shared.image(named: "pin.fill", tint: tint, pointSize: Metrics.smallIconSize, size: frame.width, scale: pass.scale)
        case .icon(let name):
            TabPackIconCache.shared.image(name: name, tint: tint, size: frame.width, scale: pass.scale)
                ?? TabSymbolCache.shared.image(named: IconCatalog.bundled.entry(for: name)?.sf ?? "questionmark.square.dashed",
                                               tint: tint, pointSize: frame.width, size: frame.width, scale: pass.scale)
        default:
            item.icon.groupChipImage(tint: tint, size: frame.width, scale: pass.scale)
        }
        var box = frame
        if item.isDormant {
            pass.ctx.setStrokeColor(pass.textTertiary.cgColor); pass.ctx.setLineWidth(1)
            pass.ctx.strokeEllipse(in: frame.insetBy(dx: 0.5, dy: 0.5))
            box = frame.insetBy(dx: frame.width * 0.2, dy: frame.height * 0.2)
        }
        if let image { VerticalTabDrawCache.drawImage(image, in: box, alpha: alpha, ctx: pass.ctx) }
    }

    func draw(_ image: CGImage, in rect: CGRect, alpha: CGFloat = 1) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        VerticalTabDrawCache.drawImage(image, in: rect, alpha: alpha, ctx: ctx)
    }

    private func drawClose(in rect: CGRect, hovered: Bool, pressed: Bool, pass: VerticalTabDrawPass) {
        if hovered || pressed, let fill = ChromeHover.fillColor(.init(hovering: hovered, pressed: pressed)) {
            let radius = min(Metrics.buttonCornerRadius(proportionalTo: rect.width), rect.height / 2)
            VerticalTabDrawCache.fillRoundedRect(pass.ctx, rect, radius: radius, color: fill.cgColor)
        }
        let side = min(pass.closeGlyphSize, rect.width)
        let tint = hovered || pressed ? pass.textPrimary : pass.textSecondary
        if let image = TabPackIconCache.shared.image(name: .actionClose, tint: tint, size: side, scale: pass.scale) {
            VerticalTabDrawCache.drawImage(image, in: CGRect(x: pass.pixel(rect.midX - side / 2), y: pass.pixel(rect.midY - side / 2),
                                                             width: side, height: side), alpha: 1, ctx: pass.ctx)
        }
    }

    // MARK: Groups and New Tab

    /// Chrome's group chip as a row: a pill of the group's color with its name, and a chevron
    /// that says whether its tabs show. The pill is the strip chip's glass with a rim
    /// (``GroupChipGlass``), or the solid fill when `sidebar.groupHeader.background` is solid.
    /// Collapsed to icons, a short bar of the color.
    private func drawGroupHeader(_ group: TabGroupItem, row: Row, pass: VerticalTabDrawPass) {
        let frame = viewRect(row.frame)
        guard showsTitles else {
            let bar = CGRect(x: frame.minX + Metrics.space1, y: frame.midY - 1.5, width: max(0, frame.width - 2 * Metrics.space1), height: 3)
            VerticalTabDrawCache.fillRoundedRect(pass.ctx, bar, radius: Metrics.capsuleRadius(bar.size), color: group.tint.headerFill.cgColor)
            return
        }
        if hovered == row.kind, pass.showsHover {
            VerticalTabDrawCache.fillRoundedRect(pass.ctx, frame, radius: metrics.cornerRadius, color: pass.hoverFill.cgColor)
        }
        let chevron = Metrics.smallIconSize, pillHeight = max(Metrics.space5, frame.height - 2 * Metrics.space1)
        // The rows' own face and size at the regular weight (`Typography.body`, as the tab titles under it), as the
        // sidebar's group headers (`SidebarStyle.groupHeaderFont`): it was the smaller caption face (Leo 2026-11-05: "this
        // strange font of the group on the side"). The color sets the group apart, not a different face.
        let iconSize = metrics.iconSize * 0.8, iconWidth = group.icon == nil ? 0 : iconSize + Metrics.space1
        let textWidth = group.name.isEmpty ? 0 : drawCache.untruncatedWidth(for: group.name, font: pass.bodyFont)
        let maxPill = max(pillHeight, frame.width - chevron - 2 * Metrics.space2)
        let pillWidth = textWidth + iconWidth == 0 ? pillHeight : min(maxPill, textWidth + iconWidth + 2 * pass.groupChipPadding)
        let pill = CGRect(x: frame.minX, y: pass.pixel(frame.midY - pillHeight / 2), width: pillWidth, height: pillHeight)
        let ink = drawGroupPill(group, in: pill, pass: pass)
        var x = pill.minX + pass.groupChipPadding
        if let icon = group.icon, let image = icon.groupChipImage(tint: ink, size: iconSize, scale: pass.scale) {
            VerticalTabDrawCache.drawImage(image, in: CGRect(x: x, y: pill.midY - iconSize / 2, width: iconSize, height: iconSize), alpha: 1, ctx: pass.ctx)
            x += iconWidth
        }
        if textWidth > 0 {
            drawCache.drawTitle(group.name, font: pass.bodyFont, lineHeight: pass.bodyLineHeight, baselineOffset: pass.bodyBaselineOffset,
                                color: ink.cgColor,
                                in: CGRect(x: x, y: pill.minY, width: max(0, pill.maxX - pass.groupChipPadding - x), height: pill.height), pass: pass)
        }
        let symbol = group.isCollapsed ? "chevron.right" : "chevron.down"
        if let image = TabSymbolCache.shared.image(named: symbol, tint: pass.textSecondary, pointSize: Metrics.smallIconSize * 0.75, size: chevron, scale: pass.scale) {
            VerticalTabDrawCache.drawImage(image, in: CGRect(x: frame.maxX - Metrics.space1 - chevron, y: frame.midY - chevron / 2, width: chevron, height: chevron), alpha: 1, ctx: pass.ctx)
        }
    }

    /// A group header's name: the tab rows' font (`Typography.body`).
    static var groupNameFont: NSFont { Typography.body }

    /// Paints a group header's pill (glass with its rim, or the solid fill) and returns the ink for its name and icon.
    /// The row's own hover fill sits behind the pill, so the glass takes no hover step of its own.
    private func drawGroupPill(_ group: TabGroupItem, in pill: CGRect, pass: VerticalTabDrawPass) -> NSColor {
        let isUnnamedSquare = group.name.isEmpty && group.icon == nil
        let radius = isUnnamedSquare ? TabStripMetrics.groupSquareCornerRadius(side: pill.height) : pill.height / 2
        let ctx = pass.ctx
        guard let paint = pass.groupChipGlass.paint(tint: group.tint, tokens: pass.tokens, opaque: pass.opaque) else {
            VerticalTabDrawCache.fillRoundedRect(ctx, pill, radius: radius, color: group.tint.chipFill.cgColor)
            return pass.textPrimary
        }
        VerticalTabDrawCache.fillRoundedRect(ctx, pill, radius: radius, color: paint.fill.cgColor)
        let hairline = Metrics.lineWidth(1 / max(pass.scale, 1))
        if hairline > 0 {
            // The rim: a hairline ring inside the pill, lit at the top (the `group` role's, as on the strip's chip);
            // under Reduce Transparency a plain separator hairline.
            let inner = pill.insetBy(dx: hairline, dy: hairline)
            let ring = CGMutablePath()
            ring.addPath(VerticalTabDrawCache.roundedRectPath(pill, radius: radius))
            ring.addPath(VerticalTabDrawCache.roundedRectPath(inner, radius: max(0, radius - hairline)))
            if pass.opaque {
                ctx.setFillColor(pass.tokens.separator.cgColor); ctx.addPath(ring); ctx.fillPath(using: .evenOdd)
            } else if let gradient = drawCache.rimGradient(isDark: pass.tokens.isDark) {
                ctx.saveGState(); ctx.addPath(ring); ctx.clip(using: .evenOdd)
                let (startY, endY) = isFlipped ? (pill.minY, pill.maxY) : (pill.maxY, pill.minY)
                ctx.drawLinearGradient(gradient, start: CGPoint(x: pill.midX, y: startY), end: CGPoint(x: pill.midX, y: endY), options: [])
                ctx.restoreGState()
            }
        }
        return paint.ink.nsColor
    }

    private func drawNewTab(_ row: Row, pass: VerticalTabDrawPass) {
        let frame = viewRect(row.frame), isHovered = hovered == row.kind
        if isHovered || press?.target == .newTab, let fill = ChromeHover.fillColor(.init(hovering: isHovered, pressed: press?.target == .newTab)) {
            VerticalTabDrawCache.fillRoundedRect(pass.ctx, frame, radius: metrics.cornerRadius, color: fill.cgColor)
        }
        let color = isHovered ? pass.textPrimary : pass.textSecondary
        let size = metrics.iconSize
        let center = CGPoint(x: showsTitles ? frame.minX + metrics.padding + size / 2 : frame.midX, y: frame.midY)
        VerticalTabDrawCache.drawPlus(at: center, arm: Metrics.space2 + Metrics.space1 / 2, color: color.cgColor, pass: pass)
        guard showsTitles else { return }
        let titleX = center.x + size / 2 + pass.iconTitleSpacing
        drawCache.drawTitle(Strings.axNewTab, font: pass.bodyFont, lineHeight: pass.bodyLineHeight, baselineOffset: pass.bodyBaselineOffset,
                            color: color.cgColor,
                            in: CGRect(x: titleX, y: frame.minY, width: max(0, frame.maxX - metrics.padding - titleX), height: frame.height), pass: pass)
    }

    func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

    // MARK: Buttons

    /// A tab row's close button (content coordinates) while it shows: titles shown, the tab closable,
    /// and the row hovered or selected (Chrome's vertical tabs).
    func closeFrame(_ row: Row) -> CGRect? { closeFrame(row, buttonSize: TabTunables.closeButtonSize.value) }

    private func closeFrame(_ row: Row, buttonSize: CGFloat) -> CGRect? {
        guard showsTitles, case .tab(let id) = row.kind, let item = model.tab(id), item.isClosable,
              hovered == row.kind || id == model.selectedID else { return nil }
        let side = min(buttonSize, row.frame.height)
        return CGRect(x: row.frame.maxX - Metrics.space1 - side, y: row.frame.midY - side / 2, width: side, height: side)
    }

    /// A tab row's speaker button (content coordinates) while the tab plays sound or is muted.
    func audioFrame(_ row: Row) -> CGRect? {
        let buttonSize = TabTunables.closeButtonSize.value
        return audioFrame(row, closeRect: closeFrame(row, buttonSize: buttonSize), buttonSize: buttonSize)
    }

    private func audioFrame(_ row: Row, closeRect: CGRect?, buttonSize: CGFloat) -> CGRect? {
        guard showsTitles, case .tab(let id) = row.kind, model.tab(id)?.audio != nil else { return nil }
        let side = min(buttonSize, row.frame.height)
        let end = closeRect?.minX ?? row.frame.maxX - Metrics.space1
        return CGRect(x: end - side, y: row.frame.midY - side / 2, width: side, height: side)
    }
}
