#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxMetalTranscript
import CmuxNextIcons

/// Draws the cmux pack's icons for the glyph atlas as the page draws them (webviews icons/IconSvg.tsx `renderIconSvg`): the line
/// drawing's paths as vectors at the box's exact size, every line 1.25 px thick in a 16 px icon and thinner or thicker with its
/// size, and nothing moved onto whole pixels. The app's own icons (`CGContext.drawIcon`) are fitted to them, so a line stood up to
/// half a pixel from the page's.
nonisolated enum AgentPaneMetalIcons {
    /// How thick a line is in the pack's grid (`ICON_STROKE` in a 16 px icon of the 24 grid).
    private static let stroke: CGFloat = 1.25 * 24 / 16
    /// The part of the grid a label line's icon shows (`row`), its lines as thick on screen.
    private static let rowCrop = CGRect(x: 2.5, y: 2.5, width: 19, height: 19)

    /// `name` as an atlas image `size` points at `scale`; nil: not one of the pack's.
    static func draw(_ name: String, _ size: CGSize, _ scale: CGFloat) -> CGImage? {
        guard let icon = MacPackIcon(atlasName: name) else { return nil }
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // From the top left, in points.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        // The disclosure turned about its middle, clockwise (y points down).
        context.translateBy(x: size.width / 2, y: size.height / 2)
        context.rotate(by: CGFloat(icon.turned) * .pi / 180)
        context.translateBy(x: -size.width / 2, y: -size.height / 2)
        guard let drawing = IconPack.bundled.drawing(for: IconName(icon.name)) else {
            // A name with no drawing in the pack: the catalog's symbol, as the app draws it.
            let graphics = NSGraphicsContext(cgContext: context, flipped: true)
            var rect = CGRect(origin: .zero, size: size)
            guard let image = NSImage.icon(IconName(icon.name), size: size.width).cgImage(forProposedRect: &rect, context: graphics, hints: nil) else { return nil }
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: size))
            return context.makeImage()
        }
        let grid = IconPack.bundled.grid
        let crop = icon.row ? rowCrop : CGRect(x: 0, y: 0, width: grid, height: grid)
        context.scaleBy(x: size.width / crop.width, y: size.height / crop.height)
        context.translateBy(x: -crop.minX, y: -crop.minY)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        let layers = drawing.layers(style: icon.solid ? .solid : .line, accent: .none)
        // The selected drawing keeps the widths it was drawn with.
        let line = icon.solid ? nil : stroke * crop.width / grid
        let authored = layers.first { $0.op == .stroke }?.width ?? stroke
        for layer in layers { draw(layer, line: line, authored: authored, in: context) }
        context.endTransparencyLayer()
        return context.makeImage()
    }

    /// `line`: how thick the drawing's lines are, `authored` in the pack; an erasing one goes with them.
    private static func draw(_ layer: IconLayer, line: CGFloat?, authored: CGFloat, in context: CGContext) {
        guard let path = CGPath.icon(layer.d) else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setBlendMode(layer.op.clears ? .destinationOut : .normal)
        context.setAlpha(layer.op.clears ? 1 : layer.alpha)
        let ink = CGColor(gray: 0, alpha: 1) // colour-allow: a mask's coverage, which the renderer tints with the palette's colour
        context.addPath(path)
        guard layer.op.strokes else {
            context.setFillColor(ink)
            return context.fillPath(using: layer.rule.cgFillRule)
        }
        context.setFillColor(ink)
        context.setLineWidth(line.map { layer.op.clears ? $0 * layer.width / authored : $0 } ?? layer.width)
        context.setLineCap(layer.cap.cgLineCap)
        context.setLineJoin(layer.join.cgLineJoin)
        if !layer.dash.isEmpty { context.setLineDash(phase: layer.dashPhase, lengths: layer.dash) }
        // Its outline filled: a round end stroked at a pixel a point is up to 0.4 lighter than what it covers.
        context.replacePathWithStrokedPath()
        context.fillPath()
    }
}
#endif
