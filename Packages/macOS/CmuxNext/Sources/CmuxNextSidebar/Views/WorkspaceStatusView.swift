import AppKit
import CmuxNextDesign

/// The status block under a workspace row's name (`WorkspaceRowContent.status`):
/// one line per status entry (icon and text in the entry's color), "N more"
/// past the limit, the newest log line with its level glyph, then the
/// progress label. The row draws its progress bar in the slot this block
/// leaves before the label (`barSlotY`). Line pitch matches
/// `SidebarLayoutMetrics.statusHeight`.
final class WorkspaceStatusView: NSView {
    private struct SymbolColorKey: Hashable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(_ color: NSColor) {
            red = color.redComponent
            green = color.greenComponent
            blue = color.blueComponent
            alpha = color.alphaComponent
        }
    }

    private struct SymbolKey: Hashable {
        let name: String
        let pointSize: CGFloat
        let color: SymbolColorKey
    }

    struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) }
            guard let resolved else { return nil }
            red = resolved.redComponent; green = resolved.greenComponent; blue = resolved.blueComponent; alpha = resolved.alphaComponent
        }
    }

    struct StatusPitch: Equatable {
        let line: CGFloat
        let bar: CGFloat

        init(_ pitch: (line: CGFloat, bar: CGFloat)) {
            line = pitch.line
            bar = pitch.bar
        }
    }

    struct PaintKey: Equatable {
        let status: SidebarWorkspaceStatus
        let font: NSFont
        let textSecondary: ColorKey
        let textTertiary: ColorKey
        let success: ColorKey
        let attention: ColorKey
        let danger: ColorKey
        let chipRadius: CGFloat
        let scale: CGFloat
        let moreText: String
    }

    struct LayoutKey: Equatable {
        let bounds: CGRect
        let status: SidebarWorkspaceStatus
        let reservesBar: Bool
        let font: NSFont
        let pitch: StatusPitch
        let pillPadding: CGFloat
        let textGeneration: Int
    }

    private static var pillHorizontalPadding: CGFloat { Metrics.space2 }
    private static let pillFillAlpha: CGFloat = 0.16
    private static let symbolCacheLimit = 32
    private static let truncatingParagraphStyle: NSParagraphStyle = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return (paragraph.copy() as? NSParagraphStyle) ?? paragraph
    }()

    private var labels: [NSTextField] = []
    private var pills: [NSView] = []
    private var status = SidebarWorkspaceStatus()
    private var reservesBar = false
    /// The font and pitch the lines were placed for (`layout`): a change in either places and redraws them again.
    private var placedFont: NSFont?
    private var placedPitch: StatusPitch?
    private(set) var appliedPaintKey: PaintKey?
    private(set) var appliedLayoutKey: LayoutKey?
    private var textGeneration = 0
    private var cachedSymbols: [SymbolKey: NSImage] = [:]
    var resolveSymbol: @MainActor (String, CGFloat, NSColor) -> NSImage? = WorkspaceStatusView.defaultResolveSymbol

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }

    /// `reservesBar`: the row has a progress bar, drawn between the log line and the label.
    func configure(_ status: SidebarWorkspaceStatus, reservesBar: Bool) {
        let metricsChanged = !status.lines.isEmpty && (
            placedFont != SidebarStyle.subtitleFont || placedPitch != StatusPitch(SidebarLayoutMetrics.statusPitch)
        )
        guard status != self.status || reservesBar != self.reservesBar || metricsChanged else { return }
        let hadLines = !self.status.lines.isEmpty
        self.status = status
        self.reservesBar = reservesBar
        while labels.count < status.lines.count {
            let pill = NSView()
            pill.wantsLayer = true
            pill.layer?.cornerCurve = .continuous
            pills.append(pill)
            addSubview(pill)

            let label = SidebarRowView.attributedLabel(font: SidebarStyle.subtitleFont)
            labels.append(label)
            addSubview(label)
        }
        for (index, label) in labels.enumerated() {
            let hidden = index >= status.lines.count
            if label.isHidden != hidden { label.isHidden = hidden }
            if pills[index].isHidden != hidden { pills[index].isHidden = hidden }
        }
        // No line before and none now (most rows): nothing to place and nothing to draw.
        guard hadLines || !status.lines.isEmpty else { return }
        needsLayout = true
        needsDisplay = true
    }

    /// Where the row's progress bar slot starts in this view: before the
    /// progress label, else after the last line.
    func barSlotY(_ metrics: SidebarLayoutMetrics) -> CGFloat {
        let index = status.lines.firstIndex { if case .progressLabel = $0 { true } else { false } } ?? status.lines.count
        return CGFloat(index) * metrics.statusLineHeight
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if !status.lines.isEmpty { needsDisplay = true }
    }

    override func updateLayer() {
        // Built here so palette colors resolve in the row's theme scope.
        // The pill width is content-sized, so a theme or font change needs a fresh layout after the attributed text
        // is rebuilt: only for a pill whose width the new text changed, or one still hidden for its first text, and
        // for lines placed for another font. A plain line's frame does not depend on its text, so a draw with the
        // same font asks for no second layout in the frame's commit.
        guard !status.lines.isEmpty else {
            appliedPaintKey = nil
            return
        }
        let font = SidebarStyle.subtitleFont
        let pitch = StatusPitch(SidebarLayoutMetrics.statusPitch)
        let scale = window?.backingScaleFactor ?? 2
        let moreText = status.lines.compactMap { if case .more(let count) = $0 { return Strings.statusMore(count) } else { return nil } }.first ?? ""
        var placesPill = placedFont != font || placedPitch != pitch
        var rebuilt = false
        performWithTheme {
            let chipRadius = Metrics.chipCornerRadius(height: font.boundingRectForFont.height)
            let paintKey: PaintKey? = if let sec = ColorKey(Palette.textSecondary, in: effectiveAppearance),
                                         let ter = ColorKey(Palette.textTertiary, in: effectiveAppearance),
                                         let suc = ColorKey(Palette.success, in: effectiveAppearance),
                                         let att = ColorKey(Palette.attention, in: effectiveAppearance),
                                         let dan = ColorKey(Palette.danger, in: effectiveAppearance) {
                PaintKey(status: status, font: font, textSecondary: sec, textTertiary: ter, success: suc,
                         attention: att, danger: dan, chipRadius: chipRadius, scale: scale, moreText: moreText)
            } else {
                nil
            }
            if let paintKey, appliedPaintKey == paintKey { return }
            for (index, line) in status.lines.enumerated() where index < labels.count {
                labels[index].attributedStringValue = text(for: line)
                Self.paint(pill: pills[index], for: line, chipRadius: chipRadius)
                guard Self.isPill(line), !placesPill else { continue }
                placesPill = pills[index].isHidden || pills[index].frame.width != Self.pillWidth(for: labels[index], maxWidth: bounds.width)
            }
            appliedPaintKey = paintKey
            rebuilt = true
        }
        if rebuilt { textGeneration &+= 1 }
        if placesPill { needsLayout = true }
    }

    /// A plain line is as wide as the block, a pill is capped at its width, and a height change follows a new pitch
    /// or bar slot (`layout`): a new size places the lines again.
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed, !status.lines.isEmpty { needsLayout = true }
    }

    override func layout() {
        super.layout()
        // No line, no frame to set. With lines, only the two values the block places them with are read
        // (`statusPitch`), not the full metrics with the sidebar's density tokens.
        guard !status.lines.isEmpty else {
            appliedLayoutKey = nil
            return
        }
        let font = SidebarStyle.subtitleFont
        let pitch = SidebarLayoutMetrics.statusPitch
        let statusPitch = StatusPitch(pitch)
        let pillPadding = Self.pillHorizontalPadding
        let layoutKey = LayoutKey(bounds: bounds, status: status, reservesBar: reservesBar, font: font,
                                  pitch: statusPitch, pillPadding: pillPadding, textGeneration: textGeneration)
        if appliedLayoutKey == layoutKey { return }
        placedFont = font
        placedPitch = statusPitch
        let (lineHeight, barHeight) = pitch
        let labelHeight = max(lineHeight, ceil(font.boundingRectForFont.height))
        var y: CGFloat = 0
        for (index, line) in status.lines.enumerated() {
            if case .progressLabel = line, reservesBar { y += barHeight }
            let rowY = y - (labelHeight - lineHeight) / 2
            guard Self.isPill(line) else {
                if !pills[index].isHidden { pills[index].isHidden = true }
                let frame = NSRect(x: 0, y: rowY, width: bounds.width, height: labelHeight)
                if labels[index].frame != frame { labels[index].frame = frame }
                y += lineHeight
                continue
            }
            let width = Self.pillWidth(for: labels[index], maxWidth: bounds.width)
            // The text arrives in updateLayer(), after the first layout; an
            // empty pill would flash as a bare sliver until then.
            let hidePill = labels[index].attributedStringValue.length == 0
            if pills[index].isHidden != hidePill { pills[index].isHidden = hidePill }
            let pillFrame = NSRect(x: 0, y: rowY, width: width, height: labelHeight)
            if pills[index].frame != pillFrame { pills[index].frame = pillFrame }
            let labelFrame = NSRect(x: pillPadding, y: rowY,
                                    width: max(0, width - pillPadding * 2), height: labelHeight)
            if labels[index].frame != labelFrame { labels[index].frame = labelFrame }
            y += lineHeight
        }
        appliedLayoutKey = layoutKey
    }

    // MARK: Text

    private static func defaultResolveSymbol(_ icon: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage.systemSymbol(icon, fallback: nil)?.withSymbolConfiguration(config)
    }

    private func cachedSymbol(_ icon: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
        var resolved: NSColor?
        effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) }
        guard let extendedSRGB = resolved else { return resolveSymbol(icon, pointSize, color) }
        let key = SymbolKey(name: icon, pointSize: pointSize, color: SymbolColorKey(extendedSRGB))
        if let cached = cachedSymbols[key] { return cached }
        guard let image = resolveSymbol(icon, pointSize, extendedSRGB) else { return nil }
        if cachedSymbols.count >= Self.symbolCacheLimit { cachedSymbols.removeAll(keepingCapacity: true) }
        cachedSymbols[key] = image
        return image
    }

    // theme-scoped: called only from updateLayer(), inside performWithTheme
    private func text(for line: SidebarWorkspaceStatus.Line) -> NSAttributedString {
        switch line {
        case .entry(let entry):
            let color = entry.tint.map(Self.color) ?? Palette.textSecondary
            return compose(icon: entry.icon, color: color, text: entry.displayText, textColor: color, image: entry.image)
        case .more(let count):
            return compose(icon: nil, color: Palette.textTertiary, text: Strings.statusMore(count), textColor: Palette.textTertiary)
        case .log(let log):
            return compose(icon: log.level.symbol, color: Self.color(log.level), text: log.text, textColor: Palette.textSecondary,
                           iconScale: 0.7)
        case .progressLabel(let label):
            return compose(icon: nil, color: Palette.textTertiary, text: label, textColor: Palette.textTertiary)
        }
    }

    private static func isPill(_ line: SidebarWorkspaceStatus.Line) -> Bool {
        if case .entry(let entry) = line { return entry.isActionable }
        return false
    }

    /// The cells own size includes the text fields inset, so the label fits
    /// its text without truncating it.
    private static func pillWidth(for label: NSTextField, maxWidth: CGFloat) -> CGFloat {
        let natural = label.cell?.cellSize.width ?? label.intrinsicContentSize.width
        return min(maxWidth, ceil(natural) + pillHorizontalPadding * 2)
    }

    // theme-scoped: called only from updateLayer(), inside performWithTheme
    private static func paint(pill: NSView, for line: SidebarWorkspaceStatus.Line, chipRadius: CGFloat) {
        guard case .entry(let entry) = line, entry.isActionable else {
            if pill.layer?.backgroundColor != nil { pill.layer?.backgroundColor = nil }
            if pill.layer?.cornerRadius != 0 { pill.layer?.cornerRadius = 0 }
            return
        }
        let color = (entry.tint.map(Self.color) ?? Palette.textSecondary).withAlphaComponent(pillFillAlpha).cgColor
        if pill.layer?.backgroundColor != color { pill.layer?.backgroundColor = color }
        if pill.layer?.cornerRadius != chipRadius { pill.layer?.cornerRadius = chipRadius }
    }

    /// `icon` is an SF Symbol name or one emoji; an unknown symbol name (or a stored asset not
    /// read yet) is left out rather than drawn as text. `image` is a stored asset's image.
    private func compose(icon: String?, color: NSColor, text: String, textColor: NSColor,
                         iconScale: CGFloat = 0.85, image: SidebarFavicon? = nil) -> NSAttributedString {
        let font = SidebarStyle.subtitleFont
        if image == nil, icon == nil || icon?.isEmpty == true {
            return NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: textColor, .paragraphStyle: Self.truncatingParagraphStyle,
            ])
        }
        let result = NSMutableAttributedString()
        if let image {
            let attachment = NSTextAttachment()
            let side = font.pointSize
            attachment.image = NSImage(cgImage: image.image, size: NSSize(width: side, height: side)) // display-write-allow: NSTextAttachment, not an NSView
            attachment.bounds = CGRect(x: 0, y: (font.capHeight - side) / 2, width: side, height: side)
            result.append(NSAttributedString(attachment: attachment))
            result.append(NSAttributedString(string: " ", attributes: [.font: font]))
        } else if let icon, !icon.isEmpty {
            if let image = cachedSymbol(icon, pointSize: font.pointSize * iconScale, color: color) {
                let attachment = NSTextAttachment()
                attachment.image = image // display-write-allow: NSTextAttachment, not an NSView
                let size = image.size
                attachment.bounds = CGRect(x: 0, y: (font.capHeight - size.height) / 2, width: size.width, height: size.height)
                result.append(NSAttributedString(attachment: attachment))
                result.append(NSAttributedString(string: " ", attributes: [.font: font]))
            } else if !icon.unicodeScalars.allSatisfy({ $0.isASCII }) {
                result.append(NSAttributedString(string: icon + " ", attributes: [.font: font]))
            }
        }
        result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: textColor]))
        result.addAttribute(.paragraphStyle, value: Self.truncatingParagraphStyle, range: NSRange(location: 0, length: result.length))
        return result
    }

    static func color(_ tint: SidebarWorkspaceStatus.Tint) -> NSColor {
        switch tint {
        case .palette(let token): token.markColor
        case .rgba(let value):
            NSColor(srgbRed: CGFloat(value >> 24 & 0xFF) / 255, green: CGFloat(value >> 16 & 0xFF) / 255,
                    blue: CGFloat(value >> 8 & 0xFF) / 255, alpha: CGFloat(value & 0xFF) / 255)
        }
    }

    /// Level colors come from the theme's palette; no blue accent.
    // theme-scoped: called only from text(for:), inside updateLayer()'s performWithTheme
    private static func color(_ level: SidebarWorkspaceStatus.LogLevel) -> NSColor {
        switch level {
        case .info, .progress: Palette.textTertiary
        case .success: Palette.success
        case .warning: Palette.attention
        case .error: Palette.danger
        }
    }
}
