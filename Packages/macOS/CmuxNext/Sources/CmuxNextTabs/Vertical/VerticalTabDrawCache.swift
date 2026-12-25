import AppKit
import CmuxNextDesign
import CoreText

/// Frame-invariant palette, font, and tunable lookups hoisted once per `VerticalTabListView.draw(_:)` pass.
@MainActor
struct VerticalTabDrawPass {
    let ctx: CGContext
    let tokens: ThemeTokens
    let scale: CGFloat
    let showsHover: Bool
    let opaque: Bool
    let iconTitleSpacing: CGFloat
    let closeGlyphSize: CGFloat
    let closeButtonSize: CGFloat
    let groupChipPadding: CGFloat
    let dividerThickness: CGFloat
    let bodyFont: NSFont
    let bodyEmphasized: NSFont
    let bodyLineHeight: CGFloat
    let emphasizedLineHeight: CGFloat
    let bodyBaselineOffset: CGFloat
    let emphasizedBaselineOffset: CGFloat
    let textPrimary: NSColor
    let textSecondary: NSColor
    let textTertiary: NSColor
    let selectionFill: NSColor
    let secondarySelectionFill: NSColor
    let hoverFill: NSColor
    let separatorCG: CGColor
    let groupChipGlass: GroupChipGlass

    init(ctx: CGContext, tokens: ThemeTokens, scale: CGFloat) {
        (self.ctx, self.tokens, self.scale) = (ctx, tokens, scale)
        showsHover = DesignSettings.shared.showsHoverFills
        opaque = ReduceTransparency.shared.isEnabled
        iconTitleSpacing = TabTunables.iconTitleSpacing.value
        closeGlyphSize = TabTunables.closeGlyphSize.value
        closeButtonSize = TabTunables.closeButtonSize.value
        groupChipPadding = TabTunables.groupChipPadding.value
        dividerThickness = Metrics.dividerThickness
        (bodyFont, bodyEmphasized) = (Typography.body, Typography.bodyEmphasized)
        bodyLineHeight = ceil(bodyFont.ascender - bodyFont.descender + bodyFont.leading)
        emphasizedLineHeight = ceil(bodyEmphasized.ascender - bodyEmphasized.descender + bodyEmphasized.leading)
        (bodyBaselineOffset, emphasizedBaselineOffset) = (bodyFont.ascender.rounded(), bodyEmphasized.ascender.rounded())
        (textPrimary, textSecondary, textTertiary) = (Palette.textPrimary, Palette.textSecondary, Palette.textTertiary)
        (selectionFill, secondarySelectionFill, hoverFill) = (Palette.selectionFill, Palette.secondarySelectionFill, Palette.hoverFill)
        separatorCG = Palette.separator.cgColor
        groupChipGlass = GroupChipGlass.current
    }

    func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
}

/// Bounded per-view draw cache and CoreGraphics helpers for ``VerticalTabListView``.
/// Keeps 120 Hz scroll and hover frames free of per-row TextKit layouts, `NSBezierPath`
/// allocations, `NSGradient` allocations, and repeated OKLCH color conversions.
@MainActor
struct VerticalTabDrawCache {
    struct TitleKey: Hashable {
        var text: String
        var fontSizeQuarterPt: Int
        var emphasized: Bool
        /// Width bucket in half-points, or -1 for untruncated measurement.
        var widthHalfPt: Int
    }

    private struct EllipsisKey: Hashable {
        var fontSizeQuarterPt: Int
        var emphasized: Bool
    }

    private struct GlassKey: Hashable {
        var token: GroupColor
        var alphaPermille: Int
    }

    struct GlassPaint {
        let gradient: CGGradient
        let stroke: CGColor
    }

    nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let maxLines = 256
    private static let maxGlassEntries = 64

    /// Two-generation bounded `CTLine` cache (at most `2 * maxLines` entries, no cold-flush cliff).
    private var lines: [TitleKey: CTLine] = [:]
    private var previousLines: [TitleKey: CTLine] = [:]
    private var widths: [TitleKey: CGFloat] = [:]
    private var ellipses: [EllipsisKey: CTLine] = [:]
    private var glassTokens: ThemeTokens?
    private var glassPaints: [GlassKey: GlassPaint] = [:]
    private var rimGradients: [Bool: (top: CGColor, bottom: CGColor, gradient: CGGradient)] = [:]

    /// Total cached `CTLine` entries across both generations (for tests).
    var cachedLineCount: Int { lines.count + previousLines.count }

    /// Drops theme-dependent color/gradient caches while keeping color-independent `CTLine`s warm.
    mutating func clearColors() {
        glassTokens = nil
        glassPaints.removeAll(keepingCapacity: true)
        rimGradients.removeAll(keepingCapacity: true)
    }

    mutating func truncatedLine(for text: String, font: NSFont, emphasized: Bool, maxWidth: CGFloat) -> CTLine {
        let fontBucket = Int((font.pointSize * 4).rounded())
        let widthBucket = Int((maxWidth * 2).rounded(.down))
        let key = TitleKey(text: text, fontSizeQuarterPt: fontBucket, emphasized: emphasized, widthHalfPt: widthBucket)
        if let hit = lines[key] { return hit }
        if let hit = previousLines[key] { promote(key, line: hit); return hit }
        let raw = Self.makeLine(text, font: font)
        let line: CTLine
        if CTLineGetTypographicBounds(raw, nil, nil, nil) > maxWidth {
            let token = ellipsis(font: font, fontBucket: fontBucket, emphasized: emphasized)
            line = CTLineCreateTruncatedLine(raw, Double(maxWidth), .end, token) ?? raw
        } else {
            line = raw
        }
        promote(key, line: line)
        return line
    }

    mutating func untruncatedWidth(for text: String, font: NSFont, emphasized: Bool) -> CGFloat {
        let fontBucket = Int((font.pointSize * 4).rounded())
        let key = TitleKey(text: text, fontSizeQuarterPt: fontBucket, emphasized: emphasized, widthHalfPt: -1)
        if let hit = widths[key] { return hit }
        let width = ceil(CGFloat(CTLineGetTypographicBounds(Self.makeLine(text, font: font), nil, nil, nil)))
        if widths.count >= 128 { widths.removeAll(keepingCapacity: true) }
        widths[key] = width
        return width
    }

    mutating func rimGradient(isDark: Bool) -> CGGradient? {
        let rim = GroupChipGlass.rim(isDark: isDark)
        let (top, bottom) = (rim.top.cgColor, rim.bottom.cgColor)
        if let cached = rimGradients[isDark], cached.top == top, cached.bottom == bottom { return cached.gradient }
        var locations: [CGFloat] = [0, 1]
        guard let gradient = CGGradient(colorsSpace: Self.srgbSpace, colors: [top, bottom] as CFArray, locations: &locations) else { return nil }
        rimGradients[isDark] = (top, bottom, gradient)
        return gradient
    }

    mutating func glassPaint(token: GroupColor, tokens: ThemeTokens, alpha: CGFloat) -> GlassPaint? {
        if glassTokens != tokens { glassTokens = tokens; glassPaints.removeAll(keepingCapacity: true) }
        let key = GlassKey(token: token, alphaPermille: Int((alpha * 1000).rounded()))
        if let cached = glassPaints[key] { return cached }
        let base = token.glassRGB(tokens: tokens).nsColor
        let color = (base.type == .componentBased && base.colorSpace == .sRGB) ? base : (base.usingColorSpace(.sRGB) ?? base)
        let lit = color.blended(withFraction: 0.45, of: .white) ?? color
        let stops = [lit.withAlphaComponent(min(1, alpha * 1.9)).cgColor,
                     color.withAlphaComponent(min(1, alpha * 1.35)).cgColor,
                     color.withAlphaComponent(alpha * 0.75).cgColor] as CFArray
        var locations: [CGFloat] = [0, 0.08, 1]
        guard let gradient = CGGradient(colorsSpace: Self.srgbSpace, colors: stops, locations: &locations) else { return nil }
        let paint = GlassPaint(gradient: gradient, stroke: color.withAlphaComponent(min(1, alpha * 1.6)).cgColor)
        if glassPaints.count >= Self.maxGlassEntries { glassPaints.removeAll(keepingCapacity: true) }
        glassPaints[key] = paint
        return paint
    }

    private mutating func promote(_ key: TitleKey, line: CTLine) {
        if lines.count >= Self.maxLines { previousLines = lines; lines.removeAll(keepingCapacity: true) }
        lines[key] = line
    }

    private mutating func ellipsis(font: NSFont, fontBucket: Int, emphasized: Bool) -> CTLine {
        let key = EllipsisKey(fontSizeQuarterPt: fontBucket, emphasized: emphasized)
        if let hit = ellipses[key] { return hit }
        if ellipses.count >= 16 { ellipses.removeAll(keepingCapacity: true) }
        let line = Self.makeLine("\u{2026}", font: font)
        ellipses[key] = line
        return line
    }

    private static func makeLine(_ text: String, font: NSFont) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(rawValue: kCTForegroundColorFromContextAttributeName as String): true,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    }

    // MARK: CoreGraphics Primitives

    static func roundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    static func fillRoundedRect(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: CGColor) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.setFillColor(color); ctx.addPath(roundedRectPath(rect, radius: radius)); ctx.fillPath()
    }

    static func strokeRoundedRect(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, lineWidth: CGFloat, color: CGColor) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.setStrokeColor(color); ctx.setLineWidth(lineWidth); ctx.addPath(roundedRectPath(rect, radius: radius)); ctx.strokePath()
    }

    static func drawImage(_ image: CGImage, in rect: CGRect, alpha: CGFloat, ctx: CGContext) {
        ctx.saveGState(); if alpha < 1 { ctx.setAlpha(alpha) }
        ctx.translateBy(x: rect.minX, y: rect.maxY); ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size)); ctx.restoreGState()
    }

    mutating func drawTitle(_ title: String, font: NSFont, lineHeight: CGFloat, baselineOffset: CGFloat,
                            emphasized: Bool, color: CGColor, in rect: CGRect, pass: VerticalTabDrawPass) {
        guard rect.width > 4 else { return }
        let line = truncatedLine(for: title, font: font, emphasized: emphasized, maxWidth: rect.width)
        let topY = pass.pixel(rect.midY - lineHeight / 2)
        let ctx = pass.ctx
        ctx.saveGState(); ctx.clip(to: rect); ctx.setFillColor(color)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: rect.minX, y: topY + baselineOffset)
        CTLineDraw(line, ctx); ctx.restoreGState()
    }

    static func drawPlus(at center: CGPoint, arm: CGFloat, color: CGColor, pass: VerticalTabDrawPass) {
        let ctx = pass.ctx
        ctx.saveGState(); ctx.setStrokeColor(color); ctx.setLineWidth(1.25); ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: pass.pixel(center.x - arm), y: pass.pixel(center.y)))
        ctx.addLine(to: CGPoint(x: pass.pixel(center.x + arm), y: pass.pixel(center.y)))
        ctx.move(to: CGPoint(x: pass.pixel(center.x), y: pass.pixel(center.y - arm)))
        ctx.addLine(to: CGPoint(x: pass.pixel(center.x), y: pass.pixel(center.y + arm)))
        ctx.strokePath(); ctx.restoreGState()
    }
}
