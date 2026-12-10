import AppKit
import CmuxAgentBrands

/// Draws catalog marks under a padding rule with the app's renderer (``AgentBrandRenderer``), measuring each mark's
/// ink once (``MarkInk``).
///
/// ```swift
/// let bench = MarkPaddingBench(sourceBoxes: ["claude": CGRect(x: 0, y: 0, width: 94, height: 94)])
/// bench.draw(.claude, rule: .envelope, in: context, slot: slot, style: .brand, dark: false, tint: ink)
/// ```
final class MarkPaddingBench {
    /// Each mark's source view box (`design/agent-icons/svg/<brand>.svg`, `<brand>.small` for the small art), in
    /// view-box units: the owner's tight crop, which ``MarkPaddingRule/current`` draws across the slot. A mark
    /// without one uses the square on its ink.
    let sourceBoxes: [String: CGRect]
    private var inks: [String: MarkInk] = [:]
    private var placements: [String: MarkPlacement] = [:]

    init(sourceBoxes: [String: CGRect] = [:]) {
        self.sourceBoxes = sourceBoxes
    }

    /// The art the catalog draws for `brand` at `pointSize` (its small art at 16 pt or less), and that art's name.
    func resolve(_ brand: AgentBrandID, pointSize: CGFloat) -> (name: String, spec: AgentBrandSpec)? {
        guard let full = AgentBrandCatalog.spec(for: brand) else { return nil }
        let small = full.small != nil && Double(pointSize) <= AgentBrandCatalog.smallPointSize
        return (small ? "\(brand.rawValue).small" : brand.rawValue, full.variant(forPointSize: Double(pointSize)))
    }

    /// The ink of `brand` as drawn at `pointSize` in `style`, or nil for a brand without a mark.
    func ink(_ brand: AgentBrandID, pointSize: CGFloat, style: AgentBrandStyle) -> MarkInk? {
        guard let art = resolve(brand, pointSize: pointSize) else { return nil }
        let key = "\(art.name)|\(style == .brand)"
        if let cached = inks[key] { return cached }
        guard let ink = MarkInk(spec: art.spec, style: style, sourceBox: sourceBoxes[art.name]) else { return nil }
        inks[key] = ink
        return ink
    }

    /// Where `rule` puts `brand` in a square slot of `slot` points.
    func placement(_ brand: AgentBrandID, rule: MarkPaddingRule, slot: CGFloat, style: AgentBrandStyle,
                   pixelsPerPoint: CGFloat = 2, legacyFill: CGFloat = 1) -> MarkPlacement? {
        guard let art = resolve(brand, pointSize: slot), let ink = self.ink(brand, pointSize: slot, style: style) else { return nil }
        let key = "\(art.name)|\(style == .brand)|\(rule.rawValue)|\(slot)|\(pixelsPerPoint)|\(legacyFill)"
        if let cached = placements[key] { return cached }
        let placement = rule.placement(of: ink, slot: slot, pixelsPerPoint: pixelsPerPoint, legacyFill: legacyFill)
        placements[key] = placement
        return placement
    }

    /// Draws `brand` under `rule` in `slot` of a top-left-origin context. `tint` paints the mono style.
    func draw(_ brand: AgentBrandID, rule: MarkPaddingRule, in context: CGContext, slot: CGRect, style: AgentBrandStyle,
              dark: Bool, tint: CGColor, pixelsPerPoint: CGFloat = 2, legacyFill: CGFloat = 1) {
        guard let art = resolve(brand, pointSize: slot.width),
              let ink = self.ink(brand, pointSize: slot.width, style: style),
              let placement = self.placement(brand, rule: rule, slot: slot.width, style: style, pixelsPerPoint: pixelsPerPoint,
                                        legacyFill: legacyFill)
        else { return }
        context.saveGState()
        defer { context.restoreGState() }
        // The owner's crop still bounds the art (Hermes Agent's portrait runs past it). The catalog column shows
        // what the catalog draws, so it takes no clip but the renderer's own.
        if rule != .catalog, let crop = ink.crop {
            let placed = placement.placed(crop)
            context.clip(to: CGRect(x: slot.minX + placed.minX * slot.width, y: slot.minY + placed.minY * slot.height,
                                    width: placed.width * slot.width, height: placed.height * slot.height))
        }
        AgentBrandRenderer.draw(art.spec, in: context, rect: placement.rect(in: slot), style: style, dark: dark, monoColor: tint)
    }
}

/// A top-left-origin bitmap page the padding gallery's sheets draw on: the page color, the text, the slot outline.
final class MarkPaddingCanvas {
    let context: CGContext
    let size: CGSize
    let dark: Bool
    /// The page's text color; ``tint`` is the color a tab or a menu's line icon draws in.
    let text: NSColor

    /// A page of `size` points at `scale` pixels per point, or nil when no bitmap can be made.
    init?(size: CGSize, dark: Bool, scale: CGFloat) {
        guard let context = CGContext(
            data: nil, width: Int((size.width * scale).rounded()), height: Int((size.height * scale).rounded()),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor((dark ? NSColor(white: 0.11, alpha: 1) : NSColor(white: 0.965, alpha: 1)).cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        self.context = context
        self.size = size
        self.dark = dark
        text = dark ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.1, alpha: 1)
    }

    var tint: CGColor { text.withAlphaComponent(0.78).cgColor }

    func write(_ string: String, at point: CGPoint, size: CGFloat = 11, weight: NSFont.Weight = .regular, alpha: CGFloat = 1) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: text.withAlphaComponent(alpha),
        ]).draw(at: point)
    }

    /// A faint line just outside `slot`, so the padding inside it shows.
    func outline(_ slot: CGRect) {
        context.setStrokeColor(CGColor(srgbRed: 1, green: 0.25, blue: 0.3, alpha: dark ? 0.5 : 0.4))
        context.setLineWidth(0.5)
        context.stroke(slot.insetBy(dx: -0.25, dy: -0.25))
    }

    /// Draws an upright image in `rect`; `smooth` false keeps each source pixel a hard square.
    func place(_ image: CGImage, in rect: CGRect, smooth: Bool = true) {
        context.saveGState()
        context.interpolationQuality = smooth ? .high : .none
        // A CGImage draws upright in a y-up space: flip about the rect.
        context.translateBy(x: 0, y: rect.minY + rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: rect)
        context.restoreGState()
    }

    func image() -> CGImage? { context.makeImage() }
}
