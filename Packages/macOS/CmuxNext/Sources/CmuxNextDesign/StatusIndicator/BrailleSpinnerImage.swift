import AppKit
import CoreText

/// The terminal braille spinner (`StatusIndicatorStyle.braille`): Rust owns its frames and cell
/// sizing math; Core Text renders the masks once per pixel size and font, then the layer tints and
/// steps their `contents` in the render server (no text layout per frame, no timer).
@MainActor
enum BrailleSpinnerImage {
    /// The frames in order. Static (Reduce Motion, loops off, occluded), the indicator keeps the first.
    static let frames = SpinnerCore.constants.frames?.compactMap(\.first) ?? []

    private struct Key: Hashable {
        var pixels: Int
        var scale: Int
        var family: String?
    }

    private static var cache: [Key: [CGImage]] = [:]
    private static let cacheLimit = SpinnerCore.constants.cacheLimit ?? 0

    /// The frames for a `side`-point square at `scale`, in `family` (the `terminal.fontFamily`
    /// override; nil or unknown falls back to the system monospaced font, and Core Text falls back
    /// per glyph when a font has no braille). Empty when nothing could be drawn.
    static func images(side: CGFloat, scale: CGFloat, family: String?) -> [CGImage] {
        let reply = SpinnerCore.value(SpinnerFrameRequest(side: Double(side), scale: Double(scale), family: family))
        guard let pixels = reply.pixels, let wireKey = reply.brailleKey,
              let keyPixels = wireKey.pixels, let keyScale = wireKey.scale else { return [] }
        let key = Key(pixels: keyPixels, scale: keyScale, family: wireKey.family)
        if let cached = cache[key] { return cached }
        let images = render(pixels: pixels, scale: scale, family: family)
        guard images.count == frames.count else { return [] }
        if cache.count > cacheLimit { cache.removeAll() }
        cache[key] = images
        return images
    }

    /// The font the frames use at `size` points.
    static func font(family: String?, size: CGFloat) -> NSFont {
        if let family, let font = NSFont(name: family, size: size) ?? NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) {
            return font
        }
        return CheckedFont.resolve(size: size) { .monospacedSystemFont(ofSize: size, weight: .regular) }
    }

    private static func render(pixels: Int, scale: CGFloat, family: String?) -> [CGImage] {
        let reference = CGFloat(SpinnerCore.constants.referenceSize ?? 0)
        let fullCell = SpinnerCore.constants.fullCell ?? ""
        guard reference > 0, !fullCell.isEmpty else { return [] }
        let cell = CTLineGetImageBounds(line(fullCell, font: font(family: family, size: reference)), nil)
        let sizing = SpinnerCore.value(SpinnerFrameRequest(side: Double(pixels) / Double(scale), scale: Double(scale),
                                                            family: family,
                                                            cell: SpinnerBounds(width: Double(cell.width), height: Double(cell.height))))
        guard let fontSize = sizing.fontSize else { return [] }
        let font = font(family: family, size: CGFloat(fontSize))
        let bounds = CTLineGetImageBounds(line(fullCell, font: font), nil)
        guard let wireOrigin = SpinnerCore.value(SpinnerFrameRequest(
            side: Double(pixels) / Double(scale), scale: Double(scale), family: family,
            fitted: SpinnerBounds(x: Double(bounds.minX), y: Double(bounds.minY), width: Double(bounds.width), height: Double(bounds.height))
        )).origin else { return [] }
        let origin = CGPoint(x: wireOrigin.x, y: wireOrigin.y)
        return frames.compactMap { frame in
            guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
            else { return nil }
            context.setShouldAntialias(true)
            context.textPosition = origin
            CTLineDraw(line(String(frame), font: font), context)
            return normalized(context)
        }
    }

    private static func normalized(_ context: CGContext) -> CGImage? {
        guard let data = context.data else { return nil }
        let count = context.width * context.height
        let bytes = data.bindMemory(to: UInt8.self, capacity: count)
        let mask = Array(UnsafeBufferPointer(start: bytes, count: count))
        guard let normalized = SpinnerCore.value(SpinnerFrameRequest(mask: mask, maskKind: .braille)).mask,
              normalized.count == count else { return nil }
        for index in 0..<count { bytes[index] = normalized[index] }
        return context.makeImage()
    }

    private static func line(_ text: String, font: NSFont) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black]))
    }
}
