public import CoreGraphics
import CCmuxMotionFFI
public import CmuxNextDesignTokens

/// What a background picture asks of the veil over it in a light theme, read once when it loads or rotates in
/// (cmux-design-core `wallpaper::legibility`): its 2nd-percentile and darkest colors after a 3 by 3 blur, and how
/// busy it is. ``veil(_:)`` turns it into the window's wash and a card's lift for a theme: the least that keeps the
/// theme's own text readable, so the picture shows as much as it can (Leo, 2026-12-11: "find the best option for
/// everything. maybe we can ave an tuomatic thing").
///
/// ```swift
/// let legibility = PictureLegibility.read(image)
/// let veil = legibility?.veil(tokens) // nil in a dark theme
/// ```
public nonisolated struct PictureLegibility: Equatable, Sendable {
    /// The 2nd-percentile color: what window text is held against.
    public let reference: ThemeRGB
    /// The darkest color: what card text is held against.
    public let darkest: ThemeRGB
    /// 0 (flat) to 1 (a dense painting).
    public let busyness: Double

    /// The wash and the card lift a light theme lays over this picture.
    public struct Veil: Equatable, Sendable {
        public let wash: Double
        public let cardLift: Double
    }

    /// The stats of `image`, drawn into a bitmap 64 pixels on its long side first (as the light field reads it);
    /// nil for an empty or fully transparent picture.
    public static func read(_ image: CGImage) -> PictureLegibility? {
        guard image.width > 0, image.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let long = 64
        let width = image.width >= image.height ? long : max(1, long * image.width / image.height)
        let height = image.width >= image.height ? max(1, long * image.height / image.width) : long
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var out = CmuxPictureLegibility()
        let ok = bytes.withUnsafeBufferPointer { pixels in
            cmux_motion_picture_legibility(pixels.baseAddress, pixels.count, UInt32(width), UInt32(height),
                                           UInt32(width * 4), &out)
        }
        guard ok else { return nil }
        return PictureLegibility(reference: ThemeRGB(red: out.reference.0, green: out.reference.1, blue: out.reference.2),
                                 darkest: ThemeRGB(red: out.darkest.0, green: out.darkest.1, blue: out.darkest.2),
                                 busyness: out.busyness)
    }

    public init(reference: ThemeRGB, darkest: ThemeRGB, busyness: Double) {
        self.reference = reference
        self.darkest = darkest
        self.busyness = busyness
    }

    /// The veil a light theme lays over this picture: its wash never heavier than the theme's own
    /// (``ThemeTokens/wallpaperTintOpacity``), its card lift what card text needs under that wash. Nil in a dark
    /// theme, which keeps its fixed tint.
    public func veil(_ tokens: ThemeTokens) -> Veil? {
        guard !tokens.isDark else { return nil }
        func triple(_ c: ThemeRGB) -> (Double, Double, Double) { (c.red, c.green, c.blue) }
        var inks = CmuxLegibilityInks(surface: triple(tokens.surfaceBackground), primary: triple(tokens.textPrimary),
                                      secondary: triple(tokens.textSecondary), tertiary: triple(tokens.textTertiary))
        var stats = CmuxPictureLegibility(reference: triple(reference), darkest: triple(darkest), busyness: busyness)
        var out = CmuxLegibilityVeil()
        guard cmux_motion_legibility_veil(&inks, &stats, tokens.wallpaperTintOpacity, &out) else { return nil }
        return Veil(wash: out.wash, cardLift: out.card_lift)
    }
}
