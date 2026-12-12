import CoreGraphics
import Foundation
import ImageIO

/// A PNG a helper sent (a custom cursor, a snapshot picture), checked before anything decodes it.
///
/// A helper is another program, and its bytes are untrusted: decoded with `NSImage(data:)` or
/// `NSBitmapImageRep(data:)`, they would run whichever of ImageIO's decoders the bytes ask for (JPEG, TIFF, GIF, and
/// many more), in cmux's process, at whatever size they claim. So the bytes must be a PNG (its signature), of at most
/// a few MiB, whose header (IHDR) gives at most the size the caller takes, before ImageIO sees them; then only
/// ImageIO's PNG decoder reads them (``decode()``). Anything else is no image: the arrow cursor, no picture.
nonisolated struct RemoteLayerPNG {
    /// Every PNG starts with these eight bytes.
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    static let typeIdentifier = "public.png"

    let data: Data
    /// The size in pixels its header gives.
    let width: Int
    let height: Int

    /// `base64` decoded, when it is a PNG of at most `maxBytes` bytes whose header gives at most `maxWidth` x
    /// `maxHeight` pixels. The text is measured before it is decoded, so a long one costs nothing.
    init?(base64: String, maxBytes: Int, maxWidth: Int, maxHeight: Int) {
        guard base64.utf8.count <= (maxBytes + 2) / 3 * 4, let data = Data(base64Encoded: base64) else { return nil }
        self.init(data: data, maxBytes: maxBytes, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    /// `data`, when it is a PNG of at most `maxBytes` bytes whose header gives at most `maxWidth` x `maxHeight` pixels.
    init?(data: Data, maxBytes: Int, maxWidth: Int, maxHeight: Int) {
        // The signature, then the first chunk, IHDR: its length (13), its type, width and height (big-endian).
        let bytes = [UInt8](data.prefix(24))
        guard data.count <= maxBytes, bytes.count == 24, bytes.starts(with: Self.signature),
              bytes[8..<16].elementsEqual([0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]) else { return nil }
        let width = bytes[16..<20].reduce(0) { $0 << 8 | Int($1) }
        let height = bytes[20..<24].reduce(0) { $0 << 8 | Int($1) }
        guard (1...maxWidth).contains(width), (1...maxHeight).contains(height) else { return nil }
        self.data = data
        self.width = width
        self.height = height
    }

    /// The image, decoded now by ImageIO's PNG decoder alone, and its size in points: its pixels at the resolution it
    /// gives (72 dpi when it gives none). Nil when ImageIO takes it for anything but a PNG of the header's size, or
    /// cannot decode it.
    func decode() -> (image: CGImage, points: CGSize)? {
        let hint: [CFString: Any] = [kCGImageSourceTypeIdentifierHint: Self.typeIdentifier, kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, hint as CFDictionary),
              CGImageSourceGetType(source) as String? == Self.typeIdentifier, CGImageSourceGetCount(source) == 1 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        guard properties[kCGImagePropertyPixelWidth] as? Int == width, properties[kCGImagePropertyPixelHeight] as? Int == height else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldAllowFloat: false]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary), image.width == width,
              image.height == height else { return nil }
        func dpi(_ key: CFString) -> Double {
            let value = (properties[key] as? NSNumber)?.doubleValue ?? 72
            return value.isFinite && value > 0 ? value : 72
        }
        return (image, CGSize(width: Double(width) * 72 / dpi(kCGImagePropertyDPIWidth), height: Double(height) * 72 / dpi(kCGImagePropertyDPIHeight)))
    }
}
