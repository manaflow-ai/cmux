// Source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/GlyphAtlas.swift (feat-cmux-next-metal-transcript): the
// same coverage + colour atlases, quarter-pixel x and shelf packing; here keyed by ListFontRegistry ids with the ink's
// polarity in the key, and SF Symbols and host images packed into the colour atlas. Dedupe into one shared text
// package later.
import CmuxMetalListCore
import CoreGraphics
import CoreText
import Metal

/// Glyphs rasterized once by CoreText into two textures, as a terminal renderer keeps its glyphs: a one-channel
/// coverage atlas for text and a BGRA atlas for colour glyphs (emoji), SF Symbol masks and host images, each packed
/// in shelves. A glyph is keyed by font, glyph id, its x position's quarter pixel and its ink's polarity, so text
/// keeps CoreText's subpixel positioning without blurring and the Mac's font smoothing weighs light-on-dark and
/// dark-on-light ink as AppKit does.
///
/// When an atlas fills it is cleared and `generation` moves on; the frame in progress is built again.
///
/// Two sides, for a renderer that draws off the main thread (`ListSurface.rendersOffMain`): the textures, the entries,
/// the packers and the settings they are drawn with belong to the thread that builds frames (the render queue, or the
/// main thread); the host's pictures (`hostImages`, `imageProvider`, `symbolSource`, `hostImage`, `symbolImage`)
/// belong to the main thread, which hands a frame the pictures it draws (`ListFramePictures`).
final class ListGlyphAtlas {
    struct Entry: Equatable {
        /// The pixels in the atlas.
        var x: UInt16, y: UInt16, width: UInt16, height: UInt16
        /// The glyph's top-left relative to the pen (left) and the baseline (up), in pixels.
        var left: Int16, top: Int16
        var color: Bool

        static let empty = Entry(x: 0, y: 0, width: 0, height: 0, left: 0, top: 0, color: false)
    }

    let device: MTLDevice
    private(set) var mono: MTLTexture
    private(set) var color: MTLTexture
    private(set) var generation = 0
    private var entries: [UInt64: Entry] = [:]
    private var symbols: [SymbolKey: Entry] = [:]
    /// Uploaded host images by key, with the version of the picture uploaded (`hostImage`): a new picture for a key,
    /// or one the host cache dropped and made again, uploads again.
    private var images: [String: (entry: Entry, version: UInt64)] = [:]
    private var monoPacker: ListShelfPacker
    private var colorPacker: ListShelfPacker
    private let fonts: ListFontRegistry
    private(set) var scale: CGFloat
    /// Font smoothing (the Mac's stem darkening, as AppKit draws text); iOS never smooths.
    var fontSmoothing: Bool
    private var scratch: [UInt8] = []
    private(set) var rasterized = 0

    /// Rasterizes an SF Symbol as a mask (any opaque ink; only alpha is read) at a scale; the host sets it.
    var symbolSource: ((ListSymbol, CGFloat) -> CGImage?)? { didSet { symbolImages.removeAll() } }
    /// Host images by key (`MetalListView.setImage(_:forKey:)`), least recently drawn evicted over the limits
    /// (`ListSurface.imageCacheLimits`); an evicted one comes back from `imageProvider` when a row draws it again.
    let hostImages = ListLRUCache<String, CGImage>(limits: .init(bytes: 64 << 20, count: 1_024))
    /// Makes a host image the cache does not hold (never set, or evicted); nil: the image is not drawn.
    var imageProvider: ((String) -> CGImage?)?
    /// Host side: the version of each picture `hostImages` holds (a picture set or made anew takes a new one).
    private var versions: [String: UInt64] = [:]
    private var nextVersion: UInt64 = 1
    /// Host side: SF Symbols rasterized for frames built off the main thread, by symbol and scale.
    private var symbolImages: [SymbolImageKey: CGImage?] = [:]

    static let subpixelSteps = 4
    static var sRGB: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() }

    init?(device: MTLDevice, fonts: ListFontRegistry, scale: CGFloat, size: Int = 2048) {
        guard let mono = Self.texture(device, .r8Unorm, size), let color = Self.texture(device, .bgra8Unorm, size) else {
            return nil
        }
        self.device = device
        self.fonts = fonts
        self.scale = scale
        self.mono = mono
        self.color = color
        #if os(macOS)
        fontSmoothing = true
        #else
        fontSmoothing = false
        #endif
        monoPacker = ListShelfPacker(size: size)
        colorPacker = ListShelfPacker(size: size)
        // Host side only: the uploaded entry stays until the atlas resets, and the version tells it is stale.
        hostImages.onEvict = { [weak self] key, _ in self?.versions[key] = nil }
    }

    private static func texture(_ device: MTLDevice, _ format: MTLPixelFormat, _ size: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size,
                                                                  mipmapped: false)
        descriptor.usage = .shaderRead
        #if os(macOS)
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        descriptor.storageMode = .shared
        #endif
        return device.makeTexture(descriptor: descriptor)
    }

    func reset(scale newScale: CGFloat? = nil) {
        ListTimelineProbe.measure("atlas.reset") {}
        if let newScale { scale = newScale }
        entries.removeAll(keepingCapacity: true)
        symbols.removeAll(keepingCapacity: true)
        images.removeAll(keepingCapacity: true)
        monoPacker = ListShelfPacker(size: mono.width)
        colorPacker = ListShelfPacker(size: color.width)
        generation += 1
    }

    /// The key of a glyph: font id, glyph id, quarter pixel, ink polarity. Distinct for every distinct input.
    @inline(__always)
    static func key(font: UInt16, glyph: UInt16, subpixel: Int, lightInk: Bool) -> UInt64 {
        UInt64(font) << 32 | UInt64(glyph) << 16 | UInt64(subpixel & 0xFF) << 1 | (lightInk ? 1 : 0)
    }

    /// The atlas entry of a glyph, rasterizing it the first time. Nil for a glyph with no pixels (a space).
    func entry(font: UInt16, glyph: UInt16, subpixel: Int, lightInk: Bool) -> Entry? {
        let key = Self.key(font: font, glyph: glyph, subpixel: subpixel, lightInk: lightInk)
        if let entry = entries[key] { return entry.width == 0 ? nil : entry }
        let entry = ListTimelineProbe.measure("glyph") {
            rasterize(font: ListTimelineProbe.measure("font") { fonts.font(font) }, glyph: glyph, subpixel: subpixel, lightInk: lightInk)
        }
        entries[key] = entry ?? .empty
        return entry
    }

    // MARK: Symbols and images

    struct SymbolKey: Hashable {
        var symbol: ListSymbol
        /// The frame's pixel size (a symbol is drawn to fit it).
        var width: Int, height: Int
    }

    /// An SF Symbol's mask, drawn by the host's rasterizer at the screen's scale: `source` (the host side, or what the
    /// main thread resolved for the frame) is asked only when the atlas does not hold it.
    func symbol(_ symbol: ListSymbol, source: (ListSymbol, CGFloat) -> CGImage?) -> Entry? {
        let key = SymbolKey(symbol: symbol, width: 0, height: 0)
        if let entry = symbols[key] { return entry.width == 0 ? nil : entry }
        guard let image = ListTimelineProbe.measure("symbol.\(symbol.name)", { source(symbol, scale) }) else {
            symbols[key] = .empty
            return nil
        }
        let entry = upload(image, premultiply: true)
        symbols[key] = entry ?? .empty
        return entry
    }

    /// The symbol drawn on the main thread for a frame built elsewhere, rasterized once per symbol and scale.
    func symbolImage(_ symbol: ListSymbol, scale: CGFloat) -> CGImage? {
        let key = SymbolImageKey(symbol: symbol, scale: scale)
        if let image = symbolImages[key] { return image }
        let image = symbolSource?(symbol, scale)
        symbolImages[key] = image
        return image
    }

    struct SymbolImageKey: Hashable {
        var symbol: ListSymbol
        var scale: CGFloat
    }

    /// Host side.
    func setImage(_ image: CGImage?, forKey key: String) {
        if let image {
            hostImages.insert(image, for: key, cost: image.bytesPerRow * image.height)
            versions[key] = takeVersion()
        } else {
            hostImages.removeValue(for: key)
            versions[key] = nil
        }
    }

    /// A frame starts: images it draws are not evicted while it is built. Host side.
    func beginFrame() { hostImages.beginPass() }

    /// The host's picture for `key` and its version, made by `imageProvider` when the cache does not hold it. Host
    /// side: the provider is the host's (the Mac sidebar's reads its own main-thread cache).
    func hostImage(_ key: String) -> ListHostImage? {
        if let held = hostImages.value(for: key), let version = versions[key] {
            return ListHostImage(image: held, version: version)
        }
        guard let image = ListTimelineProbe.measure("image.provide", { imageProvider?(key) }) else { return nil }
        hostImages.insert(image, for: key, cost: image.bytesPerRow * image.height)
        let version = takeVersion()
        versions[key] = version
        return ListHostImage(image: image, version: version)
    }

    private func takeVersion() -> UInt64 {
        defer { nextVersion &+= 1 }
        return nextVersion
    }

    /// A host image in the colour atlas (an avatar, a favicon); one larger than 256 pixels a side is scaled down.
    /// The drawing side: `host` is what `hostImage` gave for this frame.
    func image(_ key: String, host: ListHostImage?) -> Entry? {
        guard let host else { return nil }
        if let held = images[key], held.version == host.version { return held.entry.width == 0 ? nil : held.entry }
        let entry = ListTimelineProbe.measure("image.upload") { upload(host.image, premultiply: true, maxSide: 256) }
        images[key] = (entry ?? .empty, host.version)
        return entry
    }

    /// Both sides at once, for a frame built on the main thread.
    func image(_ key: String) -> Entry? { image(key, host: hostImage(key)) }

    private func upload(_ image: CGImage, premultiply: Bool, maxSide: Int = 1024) -> Entry? {
        var width = image.width, height = image.height
        if max(width, height) > maxSide {
            let factor = Double(maxSide) / Double(max(width, height))
            width = max(1, Int(Double(width) * factor))
            height = max(1, Int(Double(height) * factor))
        }
        guard width > 0, height > 0 else { return nil }
        // One pixel of clear padding so linear sampling of a scaled quad never reads a neighbour.
        var slot = colorPacker.place(width + 2, height + 2)
        if slot == nil { reset(); slot = colorPacker.place(width + 2, height + 2) }
        guard let slot else { return nil }
        let rowBytes = (width + 2) * 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * (height + 2))
        pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width + 2, height: height + 2,
                                          bitsPerComponent: 8, bytesPerRow: rowBytes, space: Self.sRGB,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue),
                  let base = raw.baseAddress else { return }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 1, y: 1, width: width, height: height))
            color.replace(region: MTLRegionMake2D(slot.0, slot.1, width + 2, height + 2), mipmapLevel: 0,
                          withBytes: base, bytesPerRow: rowBytes)
        }
        return Entry(x: UInt16(slot.0 + 1), y: UInt16(slot.1 + 1), width: UInt16(width), height: UInt16(height),
                     left: 0, top: 0, color: true)
    }

    // MARK: Glyphs

    private func rasterize(font: CTFont, glyph: UInt16, subpixel: Int, lightInk: Bool) -> Entry? {
        var cgGlyph = CGGlyph(glyph)
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &cgGlyph, &bounds, 1)
        guard !bounds.isEmpty else { return nil }
        rasterized += 1
        let isColor = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        // The middle of the quarter pixel, drawn with CoreGraphics' own subpixel quantization on (as AppKit and
        // UIKit text draws): its bins start on quarter pixels, so every pen position in this quarter would get the
        // glyph image this one does, and Metal text lands on the pixels the platform's text does.
        let shift = (CGFloat(subpixel) + 0.5) / CGFloat(Self.subpixelSteps)
        let pad: CGFloat = 2
        let x0 = floor(bounds.minX * scale + shift) - pad
        let x1 = ceil(bounds.maxX * scale + shift) + pad
        let y0 = floor(bounds.minY * scale) - pad
        let y1 = ceil(bounds.maxY * scale) + pad
        let width = Int(x1 - x0)
        let height = Int(y1 - y0)
        guard width > 0, height > 0, width < 1024, height < 1024 else { return nil }

        var slot = isColor ? colorPacker.place(width, height) : monoPacker.place(width, height)
        if slot == nil {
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
        let smooths = fontSmoothing && !isColor
        let texture = isColor ? color : mono
        let scale = scale
        scratch.withUnsafeMutableBytes { raw in
            let space = isColor ? Self.sRGB : CGColorSpaceCreateDeviceGray()
            let info: UInt32 = isColor
                ? CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                : CGImageAlphaInfo.none.rawValue
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: rowBytes, space: space, bitmapInfo: info),
                  let base = raw.baseAddress else { return }
            context.setAllowsFontSmoothing(smooths)
            context.setShouldSmoothFonts(smooths)
            context.setAllowsFontSubpixelPositioning(true)
            context.setShouldSubpixelPositionFonts(true)
            context.setAllowsFontSubpixelQuantization(true)
            context.setShouldSubpixelQuantizeFonts(true)
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            // Smoothing thickens stems by how light the ink is against what is under it: dark ink is rasterized
            // black on white and read back inverted as coverage (the transcript's verified approach).
            let inverted = smooths && !lightInk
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
            texture.replace(region: MTLRegionMake2D(ax, ay, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: rowBytes)
        }
        return Entry(x: UInt16(ax), y: UInt16(ay), width: UInt16(width), height: UInt16(height),
                     left: Int16(x0), top: Int16(y1), color: isColor)
    }
}

/// A host picture and the version the atlas uploads it under (`ListGlyphAtlas.hostImage`).
struct ListHostImage {
    let image: CGImage
    let version: UInt64
}

/// Rows ("shelves") of glyphs, each as tall as its tallest glyph.
struct ListShelfPacker {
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
