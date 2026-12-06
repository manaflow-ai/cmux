#if canImport(CoreGraphics)
import CoreGraphics
#if canImport(Accelerate)
import Accelerate
#endif
import Foundation

/// Draws marks with Core Graphics, so AppKit, UIKit and SwiftUI share one renderer.
public struct AgentBrandRenderer {
    public init() {}
    /// Builds the path for normalized data (absolute M, L, C and Z). Returns nil on malformed data.
    public static func path(_ d: String) -> CGPath? {
        let path = CGMutablePath()
        var numbers: [Double] = []
        var command: Character?
        var token = ""
        func flushNumber() -> Bool {
            guard !token.isEmpty else { return true }
            guard let value = Double(token) else { return false }
            numbers.append(value)
            token = ""
            return true
        }
        func emit() -> Bool {
            guard let command else { return numbers.isEmpty }
            let arity: Int
            switch command {
            case "M", "L": arity = 2
            case "C": arity = 6
            case "Z": arity = 0
            default: return false
            }
            if arity == 0 {
                guard numbers.isEmpty else { return false }
                path.closeSubpath()
                return true
            }
            guard !numbers.isEmpty, numbers.count.isMultiple(of: arity) else { return false }
            var index = 0
            while index < numbers.count {
                let n = numbers[index..<(index + arity)].map { CGFloat($0) }
                switch command {
                case "M": path.move(to: CGPoint(x: n[0], y: n[1]))
                case "L": path.addLine(to: CGPoint(x: n[0], y: n[1]))
                default: path.addCurve(to: CGPoint(x: n[4], y: n[5]), control1: CGPoint(x: n[0], y: n[1]), control2: CGPoint(x: n[2], y: n[3]))
                }
                index += arity
            }
            return true
        }
        for character in d {
            if character.isLetter && character != "e" && character != "E" {
                guard flushNumber(), emit() else { return nil }
                command = character
                numbers = []
            } else if character == " " || character == "," {
                guard flushNumber() else { return nil }
            } else if character == "-" && !token.isEmpty && token.last != "e" && token.last != "E" {
                guard flushNumber() else { return nil }
                token = "-"
            } else {
                token.append(character)
            }
        }
        guard flushNumber(), emit(), !path.isEmpty else { return nil }
        return path
    }

    /// Draws `spec` fitted and centered in `rect` (y-up or y-down per `flipped`).
    ///
    /// - Parameters:
    ///   - style: `.brand` paints the owner's colors and tile; `.mono` paints every path in `monoColor`.
    ///   - dark: whether the surface behind the mark is dark; picks the brand tone for that side.
    ///   - flipped: true when the context's origin is top-left (UIKit, flipped NSView, SwiftUI);
    ///     false for a bitmap context, whose origin is bottom-left.
    public static func draw(
        _ spec: AgentBrandSpec,
        in context: CGContext,
        rect: CGRect,
        style: AgentBrandStyle,
        dark: Bool,
        monoColor: CGColor,
        flipped: Bool = true
    ) {
        let tile = style == .brand ? spec.tile : nil
        guard let transform = transform(for: spec, in: rect, style: style, flipped: flipped) else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform)
        // Art may run past its view box, or past its owner's crop (Hermes Agent's portrait).
        let box = tile?.viewBox ?? spec.viewBox
        var clip = CGRect(x: box.x, y: box.y, width: box.width, height: box.height)
        if let crop = spec.crop {
            clip = clip.intersection(CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height))
        }
        context.clip(to: clip)
        if let tile {
            let tileRect = CGRect(x: tile.rect.x, y: tile.rect.y, width: tile.rect.width, height: tile.rect.height)
            context.addPath(CGPath(roundedRect: tileRect, cornerWidth: tile.radius, cornerHeight: tile.radius, transform: nil))
            context.setFillColor(color(tile.tone.rgb(dark: dark)))
            context.fillPath()
        }
        for item in spec.paths {
            guard let path = path(item.d) else { continue }
            let alpha: CGFloat
            let fill: CGColor
            switch style {
            case .brand:
                alpha = 1
                fill = color((item.tone ?? spec.tone).rgb(dark: dark))
            case .mono:
                alpha = CGFloat(item.monoOpacity)
                fill = monoColor
            }
            guard alpha > 0 else { continue }
            context.saveGState()
            context.setAlpha(alpha)
            context.addPath(path)
            if let width = item.strokeWidth {
                context.setStrokeColor(fill)
                context.setLineWidth(width)
                context.strokePath()
            } else {
                context.setFillColor(fill)
                context.fillPath(using: item.evenOdd ? .evenOdd : .winding)
            }
            context.restoreGState()
        }
        guard style == .brand else { return }
        if !spec.glows.isEmpty {
            drawGlows(spec, in: context)
        }
        for overlay in spec.overlays {
            drawOverlay(overlay, over: spec.paths, in: context)
        }
    }

    /// Maps the mark's view box (the tile's, in the brand style when the mark has one) onto `rect`,
    /// fitted and centered. nil for an empty rect.
    public static func transform(for spec: AgentBrandSpec, in rect: CGRect, style: AgentBrandStyle, flipped: Bool = true) -> CGAffineTransform? {
        let box = (style == .brand ? spec.tile?.viewBox : nil) ?? spec.viewBox
        let scale = min(rect.width / box.width, rect.height / box.height)
        guard scale.isFinite, scale > 0 else { return nil }
        let drawn = CGSize(width: box.width * scale, height: box.height * scale)
        let originX = rect.midX - drawn.width / 2
        let originY = rect.midY - drawn.height / 2
        let place = flipped
            ? CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: originX, ty: originY)
            : CGAffineTransform(a: scale, b: 0, c: 0, d: -scale, tx: originX, ty: originY + drawn.height)
        return CGAffineTransform(translationX: -box.x, y: -box.y).concatenating(place)
    }

    /// Renders a mark into an image of `pixelSize` square pixels, or nil for an empty size.
    public static func image(
        _ spec: AgentBrandSpec,
        pixelSize: Int,
        style: AgentBrandStyle,
        dark: Bool,
        monoColor: CGColor = CGColor(gray: 0, alpha: 1)
    ) -> CGImage? {
        guard pixelSize > 0,
              let context = CGContext(
                  data: nil, width: pixelSize, height: pixelSize, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        draw(spec, in: context, rect: rect, style: style, dark: dark, monoColor: monoColor, flipped: false)
        return context.makeImage()
    }

    static func color(_ rgb: UInt32, opacity: Double = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: CGFloat(opacity)
        )
    }

    private static func drawOverlay(_ overlay: AgentBrandGradient, over paths: [AgentBrandPathSpec], in context: CGContext) {
        let colors = overlay.stops.map { color($0.color, opacity: $0.opacity) } as CFArray
        let locations = overlay.stops.map { CGFloat($0.offset) }
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: locations) else { return }
        // Paths with their own tone (OpenClaw's eyes) keep it: the gradient is the mark's body color.
        for item in paths where item.strokeWidth == nil && item.tone == nil {
            guard let path = path(item.d) else { continue }
            context.saveGState()
            context.addPath(path)
            if item.evenOdd { context.clip(using: .evenOdd) } else { context.clip() }
            context.drawLinearGradient(gradient, start: CGPoint(x: overlay.x1, y: overlay.y1), end: CGPoint(x: overlay.x2, y: overlay.y2), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            context.restoreGState()
        }
    }

    /// Lays the owner's blurred color shapes over the mark, clipped to its filled paths, as the owner's
    /// full-color file masks them. The context's transform maps the view box; the shapes are blurred at
    /// the context's device resolution, so they stay smooth at every size and scale.
    private static func drawGlows(_ spec: AgentBrandSpec, in context: CGContext) {
        let box = CGRect(x: spec.viewBox.x, y: spec.viewBox.y, width: spec.viewBox.width, height: spec.viewBox.height)
        let device = context.userSpaceToDeviceSpaceTransform
        let scale = max(hypot(device.a, device.b), hypot(device.c, device.d))
        guard scale.isFinite, scale > 0, let layer = AgentBrandGlowLayer.image(for: spec, box: box, pixelsPerUnit: scale) else { return }
        // Each filled path clips with its own fill rule, so an even-odd mark's holes stay clear.
        for item in spec.paths where item.strokeWidth == nil {
            guard let path = path(item.d) else { continue }
            context.saveGState()
            context.addPath(path)
            context.clip(using: item.evenOdd ? .evenOdd : .winding)
            // `layer.rect` is in view-box units, y down; a CGImage draws with its first row at the rect's max y
            // in a y-up space, so flip about the rect (every mark's view box runs y down).
            context.translateBy(x: 0, y: layer.rect.minY + layer.rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(layer.image, in: layer.rect)
            context.restoreGState()
        }
    }
}

/// The blurred shapes of a mark, rendered at a capped resolution: they are smooth fields (the smallest
/// deviation is about 5% of the mark), so a layer about `maxPixels` across the mark loses nothing when
/// drawn larger, and a mark costs the same at every size.
enum AgentBrandGlowLayer {
    struct Layer {
        let image: CGImage
        /// Where the image goes, in view-box units (the view box plus room for the blur).
        let rect: CGRect
    }

    static let maxPixels: CGFloat = 64

    static func image(for spec: AgentBrandSpec, box: CGRect, pixelsPerUnit raw: CGFloat) -> Layer? {
        render(spec, box: box, pixelsPerUnit: min(raw, maxPixels / max(box.width, box.height)))
    }

    private static func render(_ spec: AgentBrandSpec, box: CGRect, pixelsPerUnit: CGFloat) -> Layer? {
        let maxBlur = spec.glows.map(\.blur).max() ?? 0
        // Shapes past the view box still blur into it: keep three deviations of room on every side.
        let pad = (3 * maxBlur * pixelsPerUnit).rounded(.up)
        let width = Int((box.width * pixelsPerUnit).rounded(.up) + 2 * pad)
        let height = Int((box.height * pixelsPerUnit).rounded(.up) + 2 * pad)
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let accumulated = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info),
              let shape = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
        else { return nil }
        // View-box units, y down, onto the bitmap (y up), offset by the padding.
        let place = CGAffineTransform(translationX: -box.minX, y: -box.minY)
            .concatenating(CGAffineTransform(scaleX: pixelsPerUnit, y: -pixelsPerUnit))
            .concatenating(CGAffineTransform(translationX: pad, y: CGFloat(height) - pad))
        for glow in spec.glows {
            guard let path = AgentBrandRenderer.path(glow.d) else { continue }
            shape.clear(CGRect(x: 0, y: 0, width: width, height: height))
            shape.saveGState()
            shape.concatenate(place)
            shape.addPath(path)
            shape.setFillColor(AgentBrandRenderer.color(glow.color))
            shape.fillPath()
            shape.restoreGState()
            blur(shape, sigma: glow.blur * pixelsPerUnit)
            guard let blurred = shape.makeImage() else { continue }
            // The owner's filter region bounds the blurred shape, as feGaussianBlur's does on the web.
            accumulated.saveGState()
            accumulated.clip(to: glow.region.applying(place))
            accumulated.draw(blurred, in: CGRect(x: 0, y: 0, width: width, height: height))
            accumulated.restoreGState()
        }
        guard let image = accumulated.makeImage() else { return nil }
        let unitPad = pad / pixelsPerUnit
        let rect = CGRect(x: box.minX - unitPad, y: box.minY - unitPad,
                          width: CGFloat(width) / pixelsPerUnit, height: CGFloat(height) / pixelsPerUnit)
        return Layer(image: image, rect: rect)
    }

    /// A Gaussian blur of `sigma` pixels as three box blurs, the approximation SVG's feGaussianBlur
    /// specifies (box size d = floor(sigma * 3 * sqrt(2 * pi) / 4 + 0.5)).
    private static func blur(_ context: CGContext, sigma: CGFloat) {
        #if canImport(Accelerate)
        guard sigma >= 0.5, let data = context.data else { return }
        var size = Int((sigma * 3 * (2 * Double.pi).squareRoot() / 4 + 0.5).rounded(.down))
        if size.isMultiple(of: 2) { size += 1 }
        guard size > 1 else { return }
        let rowBytes = context.bytesPerRow
        let source = vImage_Buffer(data: data, height: vImagePixelCount(context.height), width: vImagePixelCount(context.width), rowBytes: rowBytes)
        guard let scratch = malloc(rowBytes * context.height) else { return }
        defer { free(scratch) }
        let target = vImage_Buffer(data: scratch, height: source.height, width: source.width, rowBytes: rowBytes)
        let clear: [UInt8] = [0, 0, 0, 0]
        for pass in 0..<3 {
            var input = pass.isMultiple(of: 2) ? source : target
            var output = pass.isMultiple(of: 2) ? target : source
            _ = vImageBoxConvolve_ARGB8888(&input, &output, nil, 0, 0, UInt32(size), UInt32(size), clear, vImage_Flags(kvImageBackgroundColorFill))
        }
        // Three passes end in `target`: copy back into the context's own pixels.
        memcpy(data, scratch, rowBytes * context.height)
        #endif
    }
}
#endif
