import AppKit
import CmuxNextActions
import CmuxNextDesign

/// The which-key overlay: a click-through glass card (opaque under Reduce
/// Transparency, `Glass.makeOverlayPanel`) at the bottom center of the
/// shell window, presented on the window's overlay host so it stays above
/// Chromium page windows. It never takes the keyboard or the mouse: the key
/// router keeps the leader's second key. Fades follow `Motion` (shortened
/// under Reduce Motion, none at animation speed off).
final class WhichKeyOverlay {
    static let accessibilityID = "app.whichKey"
    /// Widest the overlay grows on a wide window; more rows add columns
    /// up to it, then grow each column.
    static let maxWidth: CGFloat = 960

    private let glass: OverlaySurfaceView
    private let body = WhichKeyView()
    private weak var parentWindowRef: NSWindow?
    private var handle: OverlayHandle?
    private var isDismissing = false
    private var generation = 0

    init() {
        glass = Glass.makeOverlayPanel(cornerRadius: Metrics.panelCornerRadius, interactive: false, tone: .neutralGlass(.transient))
        glass.translatesAutoresizingMaskIntoConstraints = true
        body.frame = glass.contentView.bounds
        body.autoresizingMask = [.width, .height]
        glass.contentView.addSubview(body)
        glass.setAccessibilityIdentifier(Self.accessibilityID)
    }

    /// Shows `rows` under `prefix` over `parent`, fading in unless shown.
    func present(prefix: [String], rows: [WhichKeyRow], on parent: NSWindow) {
        let wasDismissing = isDismissing
        isDismissing = false
        generation += 1
        body.update(prefix: prefix, rows: rows)
        if parentWindowRef !== parent {
            handle?.dismiss()
            handle = nil
            parentWindowRef = parent
            // The overlay follows its window's theme changes.
            parent.themeScope.addResponder(self)
        }
        themeDidChange()
        let size = body.size(fitting: min(Self.maxWidth, parent.frame.width - Metrics.space6 * 2))
        glass.setFrameSize(size)
        // Bottom center of the window (a toast sits 24 pt above its anchor's bottom edge).
        let bottom = NSRect(x: 0, y: Metrics.space6 - 24, width: parent.frame.width, height: size.height)
        if let handle, !handle.isDismissed {
            handle.update(anchor: bottom)
        } else {
            glass.alphaValue = 0
            var options = OverlayOptions(kind: .toast, anchor: bottom, passesThroughClicks: true)
            options.keepsContentAlpha = true
            handle = WindowOverlayHost.host(for: parent).present(glass, options: options)
        }
        if glass.alphaValue < 1 || wasDismissing {
            Motion.overlays.animateTimed(.fadeIn, in: glass) { glass.animator().alphaValue = 1 }
        }
    }

    func dismiss() {
        guard let handle, !handle.isDismissed, !isDismissing else { return }
        isDismissing = true
        generation += 1
        let gen = generation
        Motion.overlays.animateTimed(.fadeOut, in: glass, { glass.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self, self.generation == gen, self.isDismissing else { return }
            self.isDismissing = false
            self.handle?.dismiss()
            self.handle = nil
        })
    }
}

extension WhichKeyOverlay: ThemeResponsive {
    func themeDidChange() {
        glass.applyTheme()
        body.needsDisplay = true
    }
}

/// The overlay's body, drawn directly: the leader's keycaps and the cancel
/// hint on top, then one row per key (monospace keycap, action title) in
/// as many columns as fit. Theme tokens only, read inside `performWithTheme`.
final class WhichKeyView: NSView {
    private struct UpdateKey: Equatable {
        let prefix: [String]
        let rows: [WhichKeyRow]
        let shortcutFont: NSFont
        let bodyFont: NSFont
        let space1: CGFloat
        let space2: CGFloat
    }

    private struct CapPathKey: Hashable {
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat
        let radius: CGFloat
    }

    private var prefixCaps: [String] = []
    private var rows: [WhichKeyRow] = []
    private var columns = 1
    private var keyColumnWidth: CGFloat = 0
    private var columnWidth: CGFloat = 0
    /// Longest a title draws before it truncates.
    private static let maxTitleWidth: CGFloat = 280
    private static let maxCachedTextSizes = 256
    private static let maxCachedCapPaths = 128
    private struct TextMeasureKey: Hashable {
        let text: String
        let font: NSFont
    }
    private var cachedTextSizes: [TextMeasureKey: NSSize] = [:]
    private var cachedCapPaths: [CapPathKey: CGPath] = [:]
    private var appliedUpdateKey: UpdateKey?
    var updateApplyCount = 0
    var capPathBuildCount = 0
    var measureTextSize: @MainActor (String, NSFont) -> NSSize = { text, font in
        (text as NSString).size(withAttributes: [.font: font])
    }

    nonisolated override var isFlipped: Bool { true }

    func update(prefix: [String], rows newRows: [WhichKeyRow]) {
        let key = UpdateKey(
            prefix: prefix,
            rows: newRows,
            shortcutFont: Typography.shortcut,
            bodyFont: Typography.body,
            space1: Metrics.space1,
            space2: Metrics.space2
        )
        guard appliedUpdateKey != key else { return }
        appliedUpdateKey = key
        updateApplyCount += 1

        prefixCaps = prefix
        rows = newRows
        keyColumnWidth = rows.map { capWidth($0.key) }.max() ?? capHeight
        let titleWidth = rows.map { min(width($0.title, Typography.body), Self.maxTitleWidth) }.max() ?? 0
        columnWidth = keyColumnWidth + Metrics.space2 + titleWidth
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(WhichKeyStrings.accessibilityLabel)
        let listed = rows.map { "\($0.key): \($0.title)" }.joined(separator: ", ")
        setAccessibilityValue(listed)
        needsDisplay = true
    }

    private var inset: CGFloat { Metrics.space4 }
    private var columnGap: CGFloat { Metrics.space6 }
    private var capHeight: CGFloat {
        let font = Typography.shortcut
        return ceil(font.ascender - font.descender) + Metrics.space1 * 2
    }
    private var lineHeight: CGFloat { max(capHeight, ceil(Typography.body.ascender - Typography.body.descender)) }

    private func measuredSize(_ text: String, _ font: NSFont) -> NSSize {
        let key = TextMeasureKey(text: text, font: font)
        if let cached = cachedTextSizes[key] { return cached }
        let size = measureTextSize(text, font)
        if cachedTextSizes.count >= Self.maxCachedTextSizes { cachedTextSizes.removeAll(keepingCapacity: true) }
        cachedTextSizes[key] = size
        return size
    }

    private func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil(measuredSize(text, font).width)
    }

    private func capWidth(_ cap: String) -> CGFloat {
        max(capHeight, width(cap, Typography.shortcut) + Metrics.space2 * 2)
    }

    func capPath(for rect: NSRect, radius: CGFloat) -> CGPath {
        let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
        let key = CapPathKey(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height, radius: clamped)
        if let cached = cachedCapPaths[key] { return cached }
        let path = CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil)
        if cachedCapPaths.count >= Self.maxCachedCapPaths { cachedCapPaths.removeAll(keepingCapacity: true) }
        cachedCapPaths[key] = path
        capPathBuildCount += 1
        return path
    }

    private var rowsPerColumn: Int { max(1, (rows.count + columns - 1) / columns) }

    /// The size at most `maxWidth` wide; sets the column count it draws with.
    func size(fitting maxWidth: CGFloat) -> NSSize {
        let fit = Int((max(maxWidth - inset * 2, columnWidth) + columnGap) / (columnWidth + columnGap))
        columns = max(1, min(rows.count, fit))
        let header = prefixCaps.map(capWidth).reduce(0) { $0 + $1 + Metrics.space1 } + Metrics.space6
            + width(WhichKeyStrings.cancelHint, Typography.caption)
        let content = CGFloat(columns) * columnWidth + CGFloat(columns - 1) * columnGap
        let lines = CGFloat(rowsPerColumn)
        let height = inset * 2 + lineHeight + Metrics.space3 + lines * lineHeight + (lines - 1) * Metrics.space1
        return NSSize(width: ceil(min(maxWidth, max(header, content) + inset * 2)), height: ceil(height))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        performWithTheme {
            let fill = Palette.hoverFill.cgColor, primary = Palette.textPrimary, dimmed = Palette.textTertiary
            let shortcutFont = Typography.shortcut, bodyFont = Typography.body, captionFont = Typography.caption
            let bodyHeight = ceil(bodyFont.ascender - bodyFont.descender)
            let captionHeight = ceil(captionFont.ascender - captionFont.descender)
            let capPrimary: [NSAttributedString.Key: Any] = [.font: shortcutFont, .foregroundColor: primary]
            let capDimmed: [NSAttributedString.Key: Any] = [.font: shortcutFont, .foregroundColor: dimmed]
            let titlePrimary: [NSAttributedString.Key: Any] = [.font: bodyFont, .foregroundColor: primary, .paragraphStyle: Self.truncatingParagraphStyle]
            let titleDimmed: [NSAttributedString.Key: Any] = [.font: bodyFont, .foregroundColor: dimmed, .paragraphStyle: Self.truncatingParagraphStyle]
            let hintAttrs: [NSAttributedString.Key: Any] = [.font: captionFont, .foregroundColor: dimmed, .paragraphStyle: Self.truncatingParagraphStyle]
            let cornerRadius = Metrics.itemCornerRadius
            var x = inset
            for cap in prefixCaps {
                x += drawCap(cap, at: NSPoint(x: x, y: inset), shortcutFont: shortcutFont, fill: fill,
                             cornerRadius: cornerRadius, attributes: capPrimary, in: ctx) + Metrics.space1
            }
            let hint = WhichKeyStrings.cancelHint
            let hintWidth = width(hint, captionFont)
            drawText(hint, height: captionHeight, attributes: hintAttrs,
                     in: NSRect(x: bounds.maxX - inset - hintWidth, y: inset,
                                width: hintWidth, height: lineHeight))
            let top = inset + lineHeight + Metrics.space3
            for (index, row) in rows.enumerated() {
                let column = CGFloat(index / rowsPerColumn), line = CGFloat(index % rowsPerColumn)
                let origin = NSPoint(x: inset + column * (columnWidth + columnGap), y: top + line * (lineHeight + Metrics.space1))
                _ = drawCap(row.key, at: origin, shortcutFont: shortcutFont, fill: fill,
                            cornerRadius: cornerRadius, attributes: row.isEnabled ? capPrimary : capDimmed, in: ctx)
                let titleX = origin.x + keyColumnWidth + Metrics.space2
                drawText(row.title, height: bodyHeight, attributes: row.isEnabled ? titlePrimary : titleDimmed,
                         in: NSRect(x: titleX, y: origin.y, width: max(0, min(columnWidth - keyColumnWidth - Metrics.space2,
                                                                               bounds.maxX - inset - titleX)), height: lineHeight))
            }
        }
    }

    /// One rounded keycap at the top left of a line, in colors `draw`
    /// read in the theme scope; returns its width.
    private func drawCap(_ cap: String, at origin: NSPoint, shortcutFont: NSFont, fill: CGColor,
                         cornerRadius: CGFloat, attributes: [NSAttributedString.Key: Any], in ctx: CGContext) -> CGFloat {
        let textSize = measuredSize(cap, shortcutFont)
        let size = NSSize(width: max(capHeight, ceil(textSize.width) + Metrics.space2 * 2), height: capHeight)
        let rect = NSRect(origin: NSPoint(x: origin.x, y: origin.y + (lineHeight - size.height) / 2), size: size)
        if rect.width > 0, rect.height > 0 {
            ctx.setFillColor(fill)
            let clamped = max(0, min(cornerRadius, min(rect.width, rect.height) / 2))
            if clamped > 0 {
                ctx.addPath(capPath(for: rect, radius: clamped))
                ctx.fillPath()
            } else {
                ctx.fill(rect)
            }
        }
        (cap as NSString).draw(at: NSPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2), withAttributes: attributes)
        return size.width
    }

    private static let truncatingParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    /// One line of text, vertically centered in `rect`, truncated at its end.
    private func drawText(_ text: String, height: CGFloat, attributes: [NSAttributedString.Key: Any], in rect: NSRect) {
        (text as NSString).draw(in: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height),
                                withAttributes: attributes)
    }
}
