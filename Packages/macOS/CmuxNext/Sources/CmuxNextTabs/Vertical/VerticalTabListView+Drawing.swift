import AppKit
import CmuxNextDesign
import CmuxNextIcons

// Drawing the rows: one pass over the layout, every color resolved in the list's theme scope, so a
// theme change only needs a redraw. No animation: a change shows in the next frame.
extension VerticalTabListView {
    typealias Row = VerticalTabListLayout.Row

    private struct DrawPass {
        let ctx: CGContext
        let bodyFont: NSFont, boldFont: NSFont
        let bodyHeight: CGFloat, boldHeight: CGFloat
        let textPrimary: NSColor, textSecondary: NSColor, textTertiary: NSColor
        let selectedAttrs: [NSAttributedString.Key: Any], unselectedAttrs: [NSAttributedString.Key: Any]
    }

    func fillRoundedRect(_ rect: CGRect, radius: CGFloat, color: NSColor, in ctx: CGContext) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.setFillColor(color.cgColor)
        let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
        if clamped > 0 {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil))
            ctx.fillPath()
        } else {
            ctx.fill(rect)
        }
    }

    func strokeRoundedRect(_ rect: CGRect, radius: CGFloat, lineWidth: CGFloat, color: NSColor, in ctx: CGContext) {
        guard rect.width > 0, rect.height > 0, lineWidth > 0 else { return }
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
        if clamped > 0 {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil))
            ctx.strokePath()
        } else {
            ctx.stroke(rect)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        performWithTheme {
            if isHoverExpanded {
                // Widened over the content: an opaque panel, as the strip's own background.
                ctx.setFillColor(Palette.windowBackground.cgColor)
                ctx.fill(bounds)
                ctx.setFillColor(Palette.separator.cgColor)
                ctx.fill(CGRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height))
            }
            let bodyFont = Typography.body
            let boldFont = Typography.bodyEmphasized
            let textPrimary = Palette.textPrimary
            let textSecondary = Palette.textSecondary
            let pass = DrawPass(
                ctx: ctx, bodyFont: bodyFont, boldFont: boldFont,
                bodyHeight: ceil(bodyFont.ascender - bodyFont.descender + bodyFont.leading),
                boldHeight: ceil(boldFont.ascender - boldFont.descender + boldFont.leading),
                textPrimary: textPrimary, textSecondary: textSecondary, textTertiary: Palette.textTertiary,
                selectedAttrs: [.font: boldFont, .foregroundColor: textPrimary, .paragraphStyle: Self.truncatingTailStyle],
                unselectedAttrs: [.font: bodyFont, .foregroundColor: textSecondary, .paragraphStyle: Self.truncatingTailStyle]
            )
            let visible = CGRect(x: 0, y: scrollOffset, width: bounds.width, height: bounds.height)
            // A group with no color: one neutral pane behind its header and tabs, with a hairline rim and no hue
            // (Leo 2026-11-05: "at least slightly distinguishing from, like, literally depicting it as if it were
            // unhovered"), as the sidebar's no-color group and the strip's band draw it. Under every row, so hover and
            // selection draw over it.
            let look = VerticalNoColorGroupLook.tunable.value
            for pane in listLayout.groupPanes where look != .plain && pane.frame.intersects(visible) {
                guard model.group(pane.group)?.tint.isNone == true else { continue }
                let rect = viewRect(pane.frame)
                fillRoundedRect(rect, radius: metrics.cornerRadius, color: Palette.sidebarStep, in: ctx)
                guard look == .rimmed else { continue }
                // The `group` surface role's rim, a hairline inset half a pixel so it stays inside the pane.
                let rim = FloatingGlassStyle.group.look(isDark: themeTokens.isDark).rimTop
                let inset = 0.5 / scale, radius = metrics.cornerRadius - inset
                strokeRoundedRect(rect.insetBy(dx: inset, dy: inset), radius: radius, lineWidth: 1 / scale, color: rim.nsColor, in: ctx)
            }
            for line in listLayout.groupLines where line.frame.intersects(visible) {
                guard let group = model.group(line.group) else { continue }
                fillRoundedRect(viewRect(line.frame), radius: line.frame.width / 2, color: group.tint.headerFill, in: ctx)
            }
            let rows = listLayout.rows
            var low = 0, high = rows.count
            while low < high { let mid = (low + high) >> 1; if rows[mid].frame.maxY + 1 < visible.minY { low = mid + 1 } else { high = mid } }
            for row in rows[low...] { if row.frame.minY - 1 > visible.maxY { break }; if row.frame.insetBy(dx: 0, dy: -1).intersects(visible) { drawRow(row, pass: pass) } }
            if let drag, drag.isActive, let slot = drag.slot {
                let mark = viewRect(slot.indicator)
                fillRoundedRect(mark, radius: min(mark.width, mark.height) / 2, color: Palette.accent, in: ctx)
            }
        }
    }

    private func drawRow(_ row: Row, pass: DrawPass) {
        switch row.kind {
        case .pinned(let id), .tab(let id):
            guard let item = model.tab(id) else { return }
            drawTab(item, row: row, pass: pass)
        case .groupHeader(let id):
            guard let group = model.group(id) else { return }
            drawGroupHeader(group, row: row, pass: pass)
        case .separator:
            pass.ctx.setFillColor(Palette.separator.cgColor)
            let frame = viewRect(row.frame)
            pass.ctx.fill(CGRect(x: frame.minX + metrics.padding / 2, y: frame.midY.rounded(.down), width: max(0, frame.width - metrics.padding), height: 1 / scale))
        case .newTab:
            drawNewTab(row, pass: pass)
        }
    }

    var scale: CGFloat { window?.backingScaleFactor ?? WindowlessScale.current ?? 2 }

    // MARK: Tabs

    /// Fill behind a tab: the selection, the lighter fill of the other selected tabs, or hover.
    private func fill(for item: TabItem, hovered: Bool) -> NSColor? {
        if item.id == model.selectedID { return Palette.selectionFill }
        if model.multiSelection.isMultiple, model.multiSelection.contains(item.id) { return Palette.secondarySelectionFill }
        return hovered && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : nil
    }

    private func drawTab(_ item: TabItem, row: Row, pass: DrawPass) {
        let frame = viewRect(row.frame)
        let isHovered = hovered == row.kind
        let dragged = drag?.isActive == true && drag?.id == item.id
        let alpha: CGFloat = dragged ? 0.45 : 1
        if let fill = fill(for: item, hovered: isHovered) {
            let color = alpha < 1 ? fill.withAlphaComponent(fill.alphaComponent * alpha) : fill
            fillRoundedRect(frame, radius: metrics.cornerRadius, color: color, in: pass.ctx)
        }
        let selected = item.id == model.selectedID
        drawGlass(item, in: frame, selected: selected, hovered: isHovered, alpha: alpha, in: pass.ctx)
        let text = selected ? pass.textPrimary : pass.textSecondary
        let tile: Bool = if case .pinned = row.kind { true } else { false }
        let iconOnly = tile || !showsTitles
        let size = metrics.iconSize
        let iconX = iconOnly ? frame.midX - size / 2 : frame.minX + metrics.padding
        let iconFrame = CGRect(x: pixel(iconX), y: pixel(frame.midY - size / 2), width: size, height: size)
        // A colored tab says its color with its glass tint, so its icon keeps the row's own ink.
        drawIcon(item, in: iconFrame, tint: text, alpha: alpha, pass: pass)
        let close = closeFrame(row).map(viewRect)
        // The hovered close replaces the status. Rows without a close keep their mark in place.
        if !(isHovered && close != nil), let badge = badgeColor(item) {
            let dot = metrics.iconSize * 0.4
            let place = iconOnly || close != nil
                ? CGRect(x: iconFrame.maxX - dot * 0.6, y: iconFrame.minY - dot * 0.4, width: dot, height: dot)
                : CGRect(x: frame.maxX - metrics.padding - dot, y: frame.midY - dot / 2, width: dot, height: dot)
            pass.ctx.setFillColor(badge.cgColor)
            pass.ctx.fillEllipse(in: place)
        }
        guard !iconOnly else { return }
        var titleEnd = frame.maxX - metrics.padding
        if let close {
            drawClose(in: close, hovered: hoveredClose == item.id, pressed: press?.target == .close(item.id), pass: pass)
            titleEnd = close.minX - Metrics.space1
        }
        if let audio = audioFrame(row).map(viewRect), let sound = item.audio {
            let name: IconName = sound == .muted ? .browserTabMuted : .browserTabAudio
            let hot = hoveredAudio == item.id
            if hot, let fill = ChromeHover.fillColor(.init(hovering: true, pressed: press?.target == .audio(item.id))) {
                fillRoundedRect(audio, radius: audio.height / 2, color: fill, in: pass.ctx)
            }
            let glyph = TabCell.audioIconSize
            if let image = TabPackIconCache.shared.image(name: name, tint: hot ? pass.textPrimary : pass.textSecondary, size: glyph, scale: scale) {
                draw(image, in: CGRect(x: audio.midX - glyph / 2, y: audio.midY - glyph / 2, width: glyph, height: glyph), alpha: alpha)
            }
            titleEnd = audio.minX - Metrics.space1
        }
        let titleX = iconFrame.maxX + TabTunables.iconTitleSpacing.value
        let title = item.title.isEmpty ? Strings.untitled : item.title
        let titleRect = CGRect(x: titleX, y: frame.minY, width: max(0, titleEnd - titleX), height: frame.height)
        if alpha < 1 {
            drawTitle(title, font: selected ? pass.boldFont : pass.bodyFont, height: selected ? pass.boldHeight : pass.bodyHeight,
                      color: text.withAlphaComponent(alpha), in: titleRect)
        } else {
            drawTitle(title, height: selected ? pass.boldHeight : pass.bodyHeight,
                      attributes: selected ? pass.selectedAttrs : pass.unselectedAttrs, in: titleRect)
        }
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
    private func drawIcon(_ item: TabItem, in frame: CGRect, tint: NSColor, alpha: CGFloat, pass: DrawPass) {
        let image: CGImage? = switch item.icon {
        case .none where item.isPinned:
            TabPackIconCache.shared.image(name: .statePinned, tint: tint, size: frame.width, scale: scale)
                ?? TabSymbolCache.shared.image(named: "pin.fill", tint: tint, pointSize: Metrics.smallIconSize, size: frame.width, scale: scale)
        case .icon(let name):
            TabPackIconCache.shared.image(name: name, tint: tint, size: frame.width, scale: scale)
                ?? TabSymbolCache.shared.image(named: IconCatalog.bundled.entry(for: name)?.sf ?? "questionmark.square.dashed",
                                               tint: tint, pointSize: frame.width, size: frame.width, scale: scale)
        default:
            item.icon.groupChipImage(tint: tint, size: frame.width, scale: scale)
        }
        var box = frame
        if item.isDormant {
            pass.ctx.setStrokeColor(pass.textTertiary.cgColor)
            pass.ctx.setLineWidth(1)
            pass.ctx.strokeEllipse(in: frame.insetBy(dx: 0.5, dy: 0.5))
            box = frame.insetBy(dx: frame.width * 0.2, dy: frame.height * 0.2)
        }
        if let image { draw(image, in: box, alpha: alpha) }
    }

    private static let truncatingTailStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail; return style
    }()

    func draw(_ image: CGImage, in rect: CGRect, alpha: CGFloat = 1) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState(); if alpha < 1 { ctx.setAlpha(alpha) }
        ctx.translateBy(x: rect.minX, y: rect.maxY); ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size)); ctx.restoreGState()
    }

    private func drawTitle(_ title: String, height: CGFloat, attributes: [NSAttributedString.Key: Any], in rect: CGRect) {
        guard rect.width > 4 else { return }
        (title as NSString).draw(with: CGRect(x: rect.minX, y: pixel(rect.midY - height / 2), width: rect.width, height: height),
                                 options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                 attributes: attributes)
    }

    private func drawTitle(_ title: String, font: NSFont, height: CGFloat, color: NSColor, in rect: CGRect) {
        drawTitle(title, height: height, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: Self.truncatingTailStyle], in: rect)
    }

    private func drawClose(in rect: CGRect, hovered: Bool, pressed: Bool, pass: DrawPass) {
        if hovered || pressed, let fill = ChromeHover.fillColor(.init(hovering: hovered, pressed: pressed)) {
            let radius = min(Metrics.buttonCornerRadius(proportionalTo: rect.width), rect.height / 2)
            fillRoundedRect(rect, radius: radius, color: fill, in: pass.ctx)
        }
        let side = min(TabTunables.closeGlyphSize.value, rect.width)
        let tint = hovered || pressed ? pass.textPrimary : pass.textSecondary
        if let image = TabPackIconCache.shared.image(name: .actionClose, tint: tint, size: side, scale: scale) {
            draw(image, in: CGRect(x: pixel(rect.midX - side / 2), y: pixel(rect.midY - side / 2), width: side, height: side))
        }
    }

    // MARK: Groups and New Tab

    /// Chrome's group chip as a row: a pill of the group's color with its name, and a chevron
    /// that says whether its tabs show. The pill is the strip chip's glass with a rim
    /// (``GroupChipGlass``), or the solid fill when `sidebar.groupHeader.background` is solid.
    /// Collapsed to icons, a short bar of the color.
    private func drawGroupHeader(_ group: TabGroupItem, row: Row, pass: DrawPass) {
        let frame = viewRect(row.frame)
        guard showsTitles else {
            let bar = CGRect(x: frame.minX + Metrics.space1, y: frame.midY - 1.5, width: max(0, frame.width - 2 * Metrics.space1), height: 3)
            fillRoundedRect(bar, radius: Metrics.capsuleRadius(bar.size), color: group.tint.headerFill, in: pass.ctx)
            return
        }
        if hovered == row.kind, DesignSettings.shared.showsHoverFills {
            fillRoundedRect(frame, radius: metrics.cornerRadius, color: Palette.hoverFill, in: pass.ctx)
        }
        let chevron = Metrics.smallIconSize
        let pillHeight = max(Metrics.space5, frame.height - 2 * Metrics.space1)
        // The rows' own face and size at the regular weight (`Typography.body`, as the tab titles under it), as the
        // sidebar's group headers (`SidebarStyle.groupHeaderFont`): it was the smaller caption face (Leo 2026-11-05: "this
        // strange font of the group on the side"). The color sets the group apart, not a different face.
        let font = pass.bodyFont
        let iconSize = metrics.iconSize * 0.8
        let iconWidth = group.icon == nil ? 0 : iconSize + Metrics.space1
        let textWidth = cachedGroupNameWidth(group.name, font: font)
        let maxPill = max(pillHeight, frame.width - chevron - 2 * Metrics.space2)
        let pillWidth = textWidth + iconWidth == 0 ? pillHeight : min(maxPill, textWidth + iconWidth + 2 * TabTunables.groupChipPadding.value)
        let pill = CGRect(x: frame.minX, y: pixel(frame.midY - pillHeight / 2), width: pillWidth, height: pillHeight)
        let ink = drawGroupPill(group, in: pill, ctx: pass.ctx)
        var x = pill.minX + TabTunables.groupChipPadding.value
        if let icon = group.icon, let image = icon.groupChipImage(tint: ink, size: iconSize, scale: scale) {
            draw(image, in: CGRect(x: x, y: pill.midY - iconSize / 2, width: iconSize, height: iconSize))
            x += iconWidth
        }
        if textWidth > 0 {
            drawTitle(group.name, font: font, height: pass.bodyHeight, color: ink,
                      in: CGRect(x: x, y: pill.minY, width: max(0, pill.maxX - TabTunables.groupChipPadding.value - x), height: pill.height))
        }
        let symbol = group.isCollapsed ? "chevron.right" : "chevron.down"
        if let image = TabSymbolCache.shared.image(named: symbol, tint: pass.textSecondary, pointSize: Metrics.smallIconSize * 0.75,
                                                   size: chevron, scale: scale) {
            draw(image, in: CGRect(x: frame.maxX - Metrics.space1 - chevron, y: frame.midY - chevron / 2, width: chevron, height: chevron))
        }
    }

    /// A group header's name: the tab rows' font (`Typography.body`).
    static var groupNameFont: NSFont { Typography.body }

    /// Paints a group header's pill (glass with its rim, or the solid fill) and returns the ink for its name and icon.
    /// The row's own hover fill sits behind the pill, so the glass takes no hover step of its own.
    private func drawGroupPill(_ group: TabGroupItem, in pill: CGRect, ctx: CGContext) -> NSColor {
        let isUnnamedSquare = group.name.isEmpty && group.icon == nil
        let radius = isUnnamedSquare ? TabStripMetrics.groupSquareCornerRadius(side: pill.height) : pill.height / 2
        let tokens = themeTokens
        let opaque = ReduceTransparency.shared.isEnabled
        guard let paint = GroupChipGlass.current.paint(tint: group.tint, tokens: tokens, opaque: opaque) else {
            fillRoundedRect(pill, radius: radius, color: group.tint.chipFill, in: ctx)
            return Palette.textPrimary
        }
        fillRoundedRect(pill, radius: radius, color: paint.fill.nsColor, in: ctx)
        let hairline = Metrics.lineWidth(1 / max(scale, 1))
        if hairline > 0, pill.width > hairline * 2, pill.height > hairline * 2 {
            // The rim: a hairline ring inside the pill, lit at the top (the `group` role's, as on the strip's chip);
            // under Reduce Transparency a plain separator hairline.
            let outerRadius = max(0, min(radius, min(pill.width, pill.height) / 2))
            let inner = pill.insetBy(dx: hairline, dy: hairline)
            let innerRadius = max(0, min(radius - hairline, min(inner.width, inner.height) / 2))
            let outerPath = CGPath(roundedRect: pill, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)
            let innerPath = CGPath(roundedRect: inner, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
            if opaque {
                ctx.setFillColor(tokens.separator.nsColor.cgColor)
                ctx.addPath(outerPath)
                ctx.addPath(innerPath)
                ctx.fillPath(using: .evenOdd)
            } else {
                ctx.saveGState()
                ctx.addPath(outerPath)
                ctx.addPath(innerPath)
                ctx.clip(using: .evenOdd)
                // The list is flipped: 90 degrees runs from its top edge down.
                glassGradientCache.groupRimGradient(isDark: tokens.isDark)?.draw(in: pill, angle: isFlipped ? 90 : -90)
                ctx.restoreGState()
            }
        }
        return paint.ink.nsColor
    }

    private func drawNewTab(_ row: Row, pass: DrawPass) {
        let frame = viewRect(row.frame)
        let isHovered = hovered == row.kind
        if isHovered || press?.target == .newTab, let fill = ChromeHover.fillColor(.init(hovering: isHovered, pressed: press?.target == .newTab)) {
            fillRoundedRect(frame, radius: metrics.cornerRadius, color: fill, in: pass.ctx)
        }
        let color = isHovered ? pass.textPrimary : pass.textSecondary
        let size = metrics.iconSize
        let center = CGPoint(x: showsTitles ? frame.minX + metrics.padding + size / 2 : frame.midX, y: frame.midY)
        let arm = Metrics.space2 + Metrics.space1 / 2
        let ctx = pass.ctx
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.25)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: pixel(center.x - arm), y: pixel(center.y)))
        ctx.addLine(to: CGPoint(x: pixel(center.x + arm), y: pixel(center.y)))
        ctx.move(to: CGPoint(x: pixel(center.x), y: pixel(center.y - arm)))
        ctx.addLine(to: CGPoint(x: pixel(center.x), y: pixel(center.y + arm)))
        ctx.strokePath()
        ctx.restoreGState()
        guard showsTitles else { return }
        let titleX = center.x + size / 2 + TabTunables.iconTitleSpacing.value
        let titleRect = CGRect(x: titleX, y: frame.minY, width: max(0, frame.maxX - metrics.padding - titleX), height: frame.height)
        if isHovered {
            drawTitle(Strings.axNewTab, font: pass.bodyFont, height: pass.bodyHeight, color: color, in: titleRect)
        } else {
            drawTitle(Strings.axNewTab, height: pass.bodyHeight, attributes: pass.unselectedAttrs, in: titleRect)
        }
    }

    func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

    // MARK: Buttons

    /// A tab row's close button (content coordinates) while it shows: titles shown, the tab closable,
    /// and the row hovered or selected (Chrome's vertical tabs).
    func closeFrame(_ row: Row) -> CGRect? {
        guard showsTitles, case .tab(let id) = row.kind, let item = model.tab(id), item.isClosable,
              hovered == row.kind || id == model.selectedID else { return nil }
        let side = min(TabTunables.closeButtonSize.value, row.frame.height)
        return CGRect(x: row.frame.maxX - Metrics.space1 - side, y: row.frame.midY - side / 2, width: side, height: side)
    }

    /// A tab row's speaker button (content coordinates) while the tab plays sound or is muted.
    func audioFrame(_ row: Row) -> CGRect? {
        guard showsTitles, case .tab(let id) = row.kind, model.tab(id)?.audio != nil else { return nil }
        let side = min(TabTunables.closeButtonSize.value, row.frame.height)
        let end = closeFrame(row)?.minX ?? row.frame.maxX - Metrics.space1
        return CGRect(x: end - side, y: row.frame.midY - side / 2, width: side, height: side)
    }
}
