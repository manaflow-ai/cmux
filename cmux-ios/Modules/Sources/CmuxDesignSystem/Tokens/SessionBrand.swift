import SwiftUI

/// The cmux chevron as the app icon draws it: its geometry and its colors.
///
/// Measured from the app icon's only layer (`AppIcon.icon`, 639 x 818 px, its solid chevron
/// 457 x 636 px): geometry in units of the chevron's height, sharp corners, and a color ramp that
/// runs strictly left to right. The launch screen's `LaunchMark` image is that layer's pixels, so
/// a chevron drawn from here lands exactly on it.
///
/// These are the only saturated brand colors in the app, and they belong to the mark alone:
/// the welcome's wordmark, its cursor, and the "Connect your Mac" drawing.
public enum BrandMark {
    /// Width over height.
    public static let aspect: CGFloat = 0.7186
    /// The tip's height (the middle, to a pixel).
    public static let tipY: CGFloat = 0.4992
    /// The inner vertex (the notch), from the left.
    public static let notchX: CGFloat = 0.3884
    /// The arms' height where they are cut flat at the left: top and bottom.
    public static let topArm: CGFloat = 0.2201
    public static let bottomArm: CGFloat = 0.2217

    /// Its corners, clockwise from the top left, `height` tall at `origin`.
    public static func corners(at origin: CGPoint, height: CGFloat) -> [CGPoint] {
        let units: [CGPoint] = [
            CGPoint(x: 0, y: 0), CGPoint(x: aspect, y: tipY), CGPoint(x: 0, y: 1),
            CGPoint(x: 0, y: 1 - bottomArm), CGPoint(x: notchX, y: tipY), CGPoint(x: 0, y: topArm),
        ]
        return units.map { CGPoint(x: origin.x + $0.x * height, y: origin.y + $0.y * height) }
    }

    /// The chevron as a closed path, `height` tall at `origin`.
    public static func path(at origin: CGPoint, height: CGFloat) -> Path {
        var path = Path()
        path.addLines(corners(at: origin, height: height))
        path.closeSubpath()
        return path
    }

    /// The color ramp, sampled at 17 even steps across the solid chevron (each the mean of its
    /// column's opaque pixels), from the left edge (0) to the tip (1).
    public static let rampValues: [RGBA] = [
        0x07CCFE, 0x05CEFF, 0x0AC8FE, 0x10C1FD, 0x16B9FC, 0x1CB2FB, 0x22AAFA, 0x28A2F9,
        0x2E9BF8, 0x3494F7, 0x3A8CF6, 0x4184F5, 0x467DF5, 0x4C77F4, 0x5071F4, 0x536EF3,
        0x536DF3,
    ].map { RGBA($0) }

    /// `rampValues` as gradient stops.
    public static var ramp: [Gradient.Stop] {
        rampValues.enumerated().map { index, value in
            Gradient.Stop(color: color(value), location: CGFloat(index) / CGFloat(rampValues.count - 1))
        }
    }

    /// The ramp from `minX` (cyan) to `maxX` (indigo), for a `Canvas`.
    public static func shading(from minX: CGFloat, to maxX: CGFloat) -> GraphicsContext.Shading {
        .linearGradient(Gradient(stops: ramp), startPoint: CGPoint(x: minX, y: 0), endPoint: CGPoint(x: maxX, y: 0))
    }

    /// The app icon's gradient in three stops: cyan, blue, indigo.
    public static let gradientValues: [RGBA] = [RGBA(0x06CDFE), RGBA(0x2AA0F9), RGBA(0x5170F3)]

    /// `gradientValues` as a gradient.
    public static var gradient: Gradient { Gradient(colors: gradientValues.map(color)) }

    /// The gradient's color at `fraction` (0 = cyan, 1 = indigo), for a mark that rides across it.
    public static func gradientColor(at fraction: Double) -> Color {
        let position = min(max(fraction, 0), 1) * Double(gradientValues.count - 1)
        let index = min(Int(position), gradientValues.count - 2)
        let a = gradientValues[index], b = gradientValues[index + 1], f = position - Double(index)
        return color(RGBA(
            red: a.red + (b.red - a.red) * f, green: a.green + (b.green - a.green) * f,
            blue: a.blue + (b.blue - a.blue) * f
        ))
    }

    /// The mark's glow (the gradient's middle stop) at `opacity`.
    public static func glow(opacity: Double) -> Color {
        color(RGBA(red: gradientValues[1].red, green: gradientValues[1].green, blue: gradientValues[1].blue, alpha: opacity))
    }

    private static func color(_ value: RGBA) -> Color {
        Color(.sRGB, red: value.red, green: value.green, blue: value.blue, opacity: value.alpha)
    }
}
