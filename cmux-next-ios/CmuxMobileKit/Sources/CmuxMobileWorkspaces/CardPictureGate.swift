#if os(iOS)
import UIKit

/// Whether a card picture is a placeholder rather than a picture of the tab: the cannot-draw mark
/// (`CannotDrawMark`), or one solid colour (a capture of a surface that had drawn nothing yet, the
/// black cards of Leo's 2026-11-24 grid). A gated picture is never shown or saved; the card keeps
/// its last real picture, its text, or nothing.
enum CardPictureGate {
    static func isPlaceholder(_ image: UIImage) -> Bool {
        CannotDrawMark.isIn(image) || isSolid(image)
    }

    /// Every pixel within a few levels of the first, read on a 64-pixel-wide copy. Text, a page,
    /// a frame of any app all differ by far more somewhere.
    static func isSolid(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return false }
        let width = min(cg.width, 64)
        let height = max(1, Int((Double(cg.height) * Double(width) / Double(cg.width)).rounded()))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        let r0 = Int(bytes[0]), g0 = Int(bytes[1]), b0 = Int(bytes[2]), a0 = Int(bytes[3])
        for i in Swift.stride(from: 0, to: bytes.count, by: 4) {
            if abs(Int(bytes[i]) - r0) > 6 || abs(Int(bytes[i + 1]) - g0) > 6 || abs(Int(bytes[i + 2]) - b0) > 6
                || abs(Int(bytes[i + 3]) - a0) > 6 { return false }
        }
        return true
    }
}

/// The mark `ImageRenderer` draws in place of a view it cannot draw (any UIKit-backed view): a
/// yellow square with a red prohibition sign. A card picture holding it is never shown.
/// (The detector alone, from #53478, which `CardPictureGate` reads.)
enum CannotDrawMark {
    /// Whether `image` holds the mark: its yellow and its red together. Every second pixel of every
    /// second row is read (the mark is many points wide), about a millisecond for a card picture.
    static func isIn(_ image: UIImage) -> Bool {
        let (yellow, red) = pixels(image, stride: 2)
        return yellow >= 32 && red >= 4
    }

    /// Pixels in the mark's yellow and in its red, reading every `stride`-th pixel and row.
    static func pixels(_ image: UIImage, stride step: Int = 1) -> (yellow: Int, red: Int) {
        guard let cg = image.cgImage else { return (0, 0) }
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return (0, 0) }
        var yellow = 0, red = 0
        for y in Swift.stride(from: 0, to: height, by: step) {
            for x in Swift.stride(from: 0, to: width, by: step) {
                let i = (y * width + x) * 4
                let r = bytes[i], g = bytes[i + 1], b = bytes[i + 2]
                if r > 200, g > 180, b < 90 { yellow += 1 } else if r > 180, g < 80, b < 80 { red += 1 }
            }
        }
        return (yellow, red)
    }
}
#endif
