import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Metal

/// Glyphs rasterized once by CoreText into two textures, the way a terminal renderer (Ghostty's included) keeps
/// its glyphs: a one-channel coverage atlas for text and a BGRA atlas for color glyphs (emoji), each packed in
/// shelves. A glyph is keyed by font, glyph id and its x position's quarter pixel, so text keeps CoreText's
/// subpixel positioning without blurring.
///
/// When an atlas fills, it is cleared and `generation` moves on; glyphs are rasterized again as frames need them.
final class GlyphAtlas {
    struct Entry {
        /// The glyph's pixels in the atlas.
        var x: UInt16, y: UInt16, width: UInt16, height: UInt16
        /// The glyph's top-left relative to the pen (left) and the baseline (up), in pixels.
        var left: Int16, top: Int16
        var color: Bool
    }

    let device: MTLDevice
    private(set) var mono: MTLTexture
    private(set) var color: MTLTexture
    private(set) var generation = 0
    private var entries: [UInt64: Entry] = [:]
    private var monoPacker: ShelfPacker
    private var colorPacker: ShelfPacker
    private let fonts: TranscriptFonts
    var scale: CGFloat
    private var scratch: [UInt8] = []
    private(set) var rasterized = 0

    static let subpixelSteps = 4
    private static var sRGB: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() }

    init?(device: MTLDevice, fonts: TranscriptFonts, scale: CGFloat, size: Int = 2048) {
        guard let mono = Self.texture(device, .r8Unorm, size), let color = Self.texture(device, .bgra8Unorm, size) else {
            return nil
        }
        self.device = device
        self.fonts = fonts
        self.scale = scale
        self.mono = mono
        self.color = color
        monoPacker = ShelfPacker(size: size)
        colorPacker = ShelfPacker(size: size)
    }

    private static func texture(_ device: MTLDevice, _ format: MTLPixelFormat, _ size: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size,
                                                                  mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }

    /// Draws an icon by name at a size in points, as a mask (the renderer tints it); the host sets it
    /// (SF Symbols through AppKit or UIKit).
    var iconSource: ((String, CGSize, CGFloat) -> CGImage?)?
    private var icons: [String: Entry] = [:]

    /// A done task's tick (`TaskBox.tsx`: `M3 7.2 5.7 10 11 4.3` in a 14 px box, 2 wide, round): the page's own path.
    static let tick = "cmux-mark:tick"

    private static func drawTick(_ size: CGSize, _ scale: CGFloat) -> CGImage? {
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Down is up in the path's box.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: size.width * scale / 14, y: -size.height * scale / 14)
        context.addLines(between: [CGPoint(x: 3, y: 7.2), CGPoint(x: 5.7, y: 10), CGPoint(x: 11, y: 4.3)])
        context.setLineWidth(2)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        return context.makeImage()
    }

    func icon(named name: String, size: CGSize) -> Entry? {
        let key = "\(name)@\(Int(size.width * 4))x\(Int(size.height * 4))"
        if let entry = icons[key] { return entry.width == 0 ? nil : entry }
        guard let image = name == Self.tick ? Self.drawTick(size, scale) : iconSource?(name, size, scale) else {
            icons[key] = Entry(x: 0, y: 0, width: 0, height: 0, left: 0, top: 0, color: true)
            return nil
        }
        let width = image.width, height = image.height
        var slot = colorPacker.place(width, height)
        if slot == nil { reset(); slot = colorPacker.place(width, height) }
        guard let slot else { return nil }
        let rowBytes = width * 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: rowBytes, space: Self.sRGB,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue),
                  let base = raw.baseAddress else { return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            color.replace(region: MTLRegionMake2D(slot.0, slot.1, width, height), mipmapLevel: 0,
                          withBytes: base, bytesPerRow: rowBytes)
        }
        let entry = Entry(x: UInt16(slot.0), y: UInt16(slot.1), width: UInt16(width), height: UInt16(height),
                          left: 0, top: 0, color: true)
        icons[key] = entry
        return entry
    }

    /// Whether text is lighter than its background (a dark palette). Mac font smoothing thickens stems by how light
    /// the text is against what is under it, so a glyph is rasterized in the palette's own polarity: light on dark
    /// as is, dark on light as black on white, inverted to coverage. One polarity for both drew light mode's text
    /// about a quarter heavier than React's (verifier on 9fd0e4a). A change starts the atlas over.
    private(set) var lightText = true

    func setLightText(_ light: Bool) {
        guard light != lightText else { return }
        lightText = light
        reset()
    }

    func reset(scale newScale: CGFloat? = nil) {
        if let newScale { scale = newScale }
        entries.removeAll(keepingCapacity: true)
        icons.removeAll(keepingCapacity: true)
        monoPacker = ShelfPacker(size: mono.width)
        colorPacker = ShelfPacker(size: color.width)
        generation += 1
    }

    @inline(__always)
    static func key(font: UInt16, glyph: UInt16, subpixel: Int) -> UInt64 {
        UInt64(font) << 32 | UInt64(glyph) << 8 | UInt64(subpixel)
    }

    /// The atlas entry of a glyph, rasterizing it the first time. Nil for a glyph with no pixels (a space).
    func entry(font: UInt16, glyph: UInt16, subpixel: Int) -> Entry? {
        let key = Self.key(font: font, glyph: glyph, subpixel: subpixel)
        if let entry = entries[key] { return entry.width == 0 ? nil : entry }
        let entry = rasterize(font: fonts.font(font), glyph: glyph, subpixel: subpixel)
        entries[key] = entry ?? Entry(x: 0, y: 0, width: 0, height: 0, left: 0, top: 0, color: false)
        return entry
    }

    private func rasterize(font: CTFont, glyph: UInt16, subpixel: Int) -> Entry? {
        var cgGlyph = CGGlyph(glyph)
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &cgGlyph, &bounds, 1)
        guard !bounds.isEmpty else { return nil }
        rasterized += 1
        let isColor = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        let shift = CGFloat(subpixel) / CGFloat(Self.subpixelSteps)
        let pad: CGFloat = 1
        let x0 = floor(bounds.minX * scale + shift) - pad
        let x1 = ceil(bounds.maxX * scale + shift) + pad
        let y0 = floor(bounds.minY * scale) - pad
        let y1 = ceil(bounds.maxY * scale) + pad
        let width = Int(x1 - x0)
        let height = Int(y1 - y0)
        guard width > 0, height > 0, width < 1024, height < 1024 else { return nil }

        var slot = isColor ? colorPacker.place(width, height) : monoPacker.place(width, height)
        if slot == nil {
            // Full: start over. Glyphs of the frame in progress rasterize again into the empty atlas.
            reset()
            slot = isColor ? colorPacker.place(width, height) : monoPacker.place(width, height)
        }
        guard let slot else { return nil }
        let (ax, ay) = slot

        let bytesPerPixel = isColor ? 4 : 1
        let rowBytes = width * bytesPerPixel
        let needed = rowBytes * height
        if scratch.count < needed { scratch = [UInt8](repeating: 0, count: needed) } else {
            scratch.withUnsafeMutableBufferPointer { UnsafeMutableBufferPointer(rebasing: $0[0..<needed]).update(repeating: 0) }
        }
        scratch.withUnsafeMutableBytes { raw in
            let space = isColor ? Self.sRGB : CGColorSpaceCreateDeviceGray()
            let info: UInt32 = isColor
                ? CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                : CGImageAlphaInfo.none.rawValue
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: rowBytes, space: space, bitmapInfo: info),
                  let base = raw.baseAddress else { return }
            // The Mac draws text with font smoothing, as a browser (`-webkit-font-smoothing: subpixel-antialiased`,
            // the React pane's) and AppKit do: CoreText thickens the stems. Without it the Metal half's text drew
            // thinner than React's (verifier on 215a408). iOS does not smooth; color glyphs never do.
            #if os(macOS)
            let smooths = !isColor
            #else
            let smooths = false
            #endif
            context.setAllowsFontSmoothing(smooths)
            context.setShouldSmoothFonts(smooths)
            context.setAllowsFontSubpixelPositioning(true)
            context.setShouldSubpixelPositionFonts(true)
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            // Dark on light: an opaque white cell and black ink, read back as coverage below.
            let inverted = smooths && !lightText
            if inverted {
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(gray: 0, alpha: 1)
            } else if !isColor {
                context.setFillColor(gray: 1, alpha: 1)
            }
            context.scaleBy(x: scale, y: scale)
            var position = CGPoint(x: (-x0 + shift) / scale, y: -y0 / scale)
            CTFontDrawGlyphs(font, &cgGlyph, &position, 1, context)
            if inverted {
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                for i in 0..<needed { bytes[i] = 255 &- bytes[i] }
            }
            let texture = isColor ? color : mono
            texture.replace(region: MTLRegionMake2D(ax, ay, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: rowBytes)
        }
        return Entry(x: UInt16(ax), y: UInt16(ay), width: UInt16(width), height: UInt16(height),
                     left: Int16(x0), top: Int16(y1), color: isColor)
    }
}

/// Rows ("shelves") of glyphs, each as tall as its tallest glyph.
struct ShelfPacker {
    let size: Int
    private var shelfY = 0
    private var shelfHeight = 0
    private var cursorX = 0

    init(size: Int) { self.size = size }

    mutating func place(_ width: Int, _ height: Int) -> (Int, Int)? {
        if cursorX + width > size {
            shelfY += shelfHeight
            shelfHeight = 0
            cursorX = 0
        }
        guard shelfY + height <= size, width <= size else { return nil }
        let origin = (cursorX, shelfY)
        cursorX += width
        shelfHeight = max(shelfHeight, height)
        return origin
    }
}
