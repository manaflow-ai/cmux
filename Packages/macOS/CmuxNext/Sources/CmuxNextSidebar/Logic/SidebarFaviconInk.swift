import CoreGraphics
import Foundation

/// What a favicon's opaque pixels look like, measured once per image (`SidebarFaviconRenditions`): whether it is one
/// grey ink (a GitHub mark, a Vercel triangle: low saturation, mostly one luminance) and that ink's luminance.
///
/// A monochrome favicon picked for a light page can vanish on a dark sidebar (Lawrence msg 19869, the GitHub mark as a
/// muddy circle); ``SidebarFaviconStyle`` uses this to redraw only those favicons, never a colourful one.
nonisolated struct SidebarFaviconInk: Equatable, Sendable {
    /// Low saturation and mostly one luminance: the favicon can draw as a template in any ink without losing detail.
    var isMonochrome: Bool
    /// The mean WCAG relative luminance (0 black, 1 white) of the opaque pixels.
    var luminance: Double

    /// Side of the bitmap the image is measured at: enough for a favicon's shape, cheap for a 256 px icon.
    static let sampleSide = 32
    /// Alpha (of 255) a pixel needs to count as ink, so the antialiased fringe does not count.
    static let opaque: UInt8 = 128
    /// Chroma (max minus min channel, 0...1) above which a pixel counts as coloured.
    static let colouredChroma = 0.18
    /// Share of coloured ink pixels a monochrome favicon may have (a stray tinted antialias pixel).
    static let colouredShare = 0.06
    /// How far (relative luminance) an ink pixel may sit from the median and still be the same ink.
    static let luminanceSpread = 0.12
    /// Share of ink pixels that must be within ``luminanceSpread`` of the median: "mostly one luminance".
    static let oneInkShare = 0.85

    /// Precomputed WCAG sRGB linearization table for opaque 8-bit channels (`0...255`), avoiding
    /// up to 3,072 `pow()` calls per favicon measurement on the main actor.
    private static let sRGBLinearLUT: [Double] = (0..<256).map { value in
        let channel = Double(value) / 255.0
        return channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    /// `floor(colouredChroma * 255.0)`: for `alpha == 255`, `Double(hi - lo) / 255.0 > 0.18`
    /// holds if and only if `hi - lo > 45` (`45 / 255 = 0.17647`, `46 / 255 = 0.18039`).
    private static let opaqueColouredDelta: UInt8 = 45

    /// Measures `image`, or nil when it has no opaque pixel.
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)

    static func measure(_ image: CGImage) -> SidebarFaviconInk? {
        let side = sampleSide
        guard let space = Self.srgbSpace,
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var luminances: [Double] = []
        luminances.reserveCapacity(side * side)
        var luminanceSum = 0.0
        var coloured = 0
        for index in 0..<(side * side) {
            let offset = index * 4
            let alpha = pixels[offset + 3]
            guard alpha >= opaque else { continue }
            let rb = pixels[offset]
            let gb = pixels[offset + 1]
            let bb = pixels[offset + 2]
            let lum: Double
            if alpha == 255 {
                let hi = max(rb, max(gb, bb))
                let lo = min(rb, min(gb, bb))
                if hi &- lo > opaqueColouredDelta { coloured += 1 }
                lum = 0.2126 * sRGBLinearLUT[Int(rb)]
                    + 0.7152 * sRGBLinearLUT[Int(gb)]
                    + 0.0722 * sRGBLinearLUT[Int(bb)]
            } else {
                let a = Double(alpha)
                // Premultiplied: divide the alpha back out.
                let r = Double(rb) / a
                let g = Double(gb) / a
                let b = Double(bb) / a
                if max(r, g, b) - min(r, g, b) > colouredChroma { coloured += 1 }
                lum = relativeLuminance(r, g, b)
            }
            luminanceSum += lum
            luminances.append(lum)
        }
        guard !luminances.isEmpty else { return nil }
        let count = Double(luminances.count)
        let mean = luminanceSum / count
        luminances.sort()
        let median = luminances[luminances.count / 2]
        var oneInkCount = 0
        for luminance in luminances where abs(luminance - median) <= luminanceSpread {
            oneInkCount += 1
        }
        let oneInk = Double(oneInkCount) / count
        return SidebarFaviconInk(isMonochrome: Double(coloured) / count <= colouredShare && oneInk >= oneInkShare,
                                 luminance: mean)
    }

    /// WCAG contrast ratio of this ink on a ground of relative luminance `ground` (1...21).
    func contrast(onGround ground: Double) -> Double {
        let lighter = max(luminance, ground), darker = min(luminance, ground)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// WCAG relative luminance of an sRGB colour (channels 0...1).
    static func relativeLuminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}
