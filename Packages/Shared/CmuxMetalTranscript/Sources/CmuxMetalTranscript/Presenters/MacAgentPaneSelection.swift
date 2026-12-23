import CmuxMetalTranscriptCore
import Foundation

/// The pane's selection fill (webviews `ui/adaptiveSelection.ts`, `ui/highlightContrast.ts` `fitHighlightOn`, colour
/// math `theme/color.ts`): the theme's selection colour (`--cmux-text-selection`), kept where it stands off every
/// surface under the selection's two ends by 1.3:1 with its text still reading, else its OKLCH lightness stepped away
/// from the surface until it does. A selection on the page alone keeps the theme's colour; one that touches a prompt
/// bubble darkens (light: #ACD9FF on the page, #99C5EB with a bubble). Opaque, drawn under the glyphs.
enum MacAgentPaneSelection {
    struct RGB { var r, g, b: Double }

    /// How far a fill stands from what is under it, and its words from the fill (WCAG 2 contrast; `HIGHLIGHT_FLOORS`).
    struct Floor { var surface: Double, ink: Double }
    static let selected = Floor(surface: 1.3, ink: 4.5), found = Floor(surface: 1.3, ink: 4.5), current = Floor(surface: 3, ink: 4.5)

    /// `base` (alpha `alpha`) fit to `surfaces`, its text `ink`; floors 1.3 (surface) and 4.5 (ink), as React's.
    static func fit(base: RGB, alpha: Double, surfaces: [RGB], ink: RGB) -> RGB {
        fit(base: base, alpha: alpha, surfaces: surfaces, ink: ink, floor: selected).fill
    }

    /// `freeInk`: the words take black or white where the fill leaves `ink` unread (Find's current match draws its own).
    static func fit(base: RGB, alpha: Double, surfaces: [RGB], ink: RGB, floor: Floor, freeInk: Bool = false) -> (fill: RGB, ink: RGB) {
        let inkSlack = 1.15
        func over(_ surface: RGB) -> RGB {
            RGB(r: base.r * alpha + surface.r * (1 - alpha), g: base.g * alpha + surface.g * (1 - alpha),
                b: base.b * alpha + surface.b * (1 - alpha))
        }
        guard var worst = surfaces.first else { return (over(RGB(r: 1, g: 1, b: 1)), ink) }
        for surface in surfaces where contrast(over(surface), surface) < contrast(over(worst), worst) { worst = surface }
        let start = over(worst)
        func least(_ ink: RGB) -> Double {
            freeInk ? floor.ink : min(floor.ink, (surfaces.map { contrast(ink, $0) }.min() ?? floor.ink) / (floor.surface * inkSlack))
        }
        func score(_ fill: RGB, _ ink: RGB) -> Double {
            min(contrast(ink, fill) / least(ink), surfaces.map { contrast(fill, $0) / floor.surface }.min() ?? 1)
        }
        if score(start, ink) >= 1 { return (start, ink) }
        var best = (fill: start, ink: ink), bestScore = score(start, ink)
        let origin = toOklch(start), surfaceL = toOklch(worst).l
        for ink in freeInk ? [ink, RGB(r: 0, g: 0, b: 0), RGB(r: 1, g: 1, b: 1)] : [ink] {
            let inkL = toOklch(ink).l, toward: Double = inkL != surfaceL ? (inkL > surfaceL ? 1 : -1) : 1
            for direction in [toward, -toward] {
                var l = origin.l
                while l >= 0, l <= 1 {
                    let fill = paintable(fromOklch(l: l, c: origin.c, h: origin.h))
                    let value = score(fill, ink)
                    if value >= 1 { return (fill, ink) }
                    if value > bestScore { best = (fill, ink); bestScore = value }
                    if direction == toward, contrast(ink, fill) < least(ink) { break }
                    l += direction * 0.01
                }
            }
        }
        return best
    }

    /// Black or white, whichever reads better on `fill` (`readableInk`).
    static func readable(on fill: RGB) -> RGB {
        let black = RGB(r: 0, g: 0, b: 0), white = RGB(r: 1, g: 1, b: 1)
        return contrast(black, fill) >= contrast(white, fill) ? black : white
    }

    static func rgb(_ hex: UInt32) -> RGB {
        RGB(r: Double((hex >> 16) & 0xFF) / 255, g: Double((hex >> 8) & 0xFF) / 255, b: Double(hex & 0xFF) / 255)
    }

    static func rgba(_ color: RGB) -> RGBA {
        RGBA(Float(color.r), Float(color.g), Float(color.b), 1)
    }

    private static func paintable(_ color: RGB) -> RGB {
        func channel(_ value: Double) -> Double { (min(max(value, 0), 1) * 255).rounded() / 255 }
        return RGB(r: channel(color.r), g: channel(color.g), b: channel(color.b))
    }

    private static func toLinear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    private static func fromLinear(_ c: Double) -> Double { c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055 }

    private static func contrast(_ a: RGB, _ b: RGB) -> Double {
        func luminance(_ c: RGB) -> Double { 0.2126 * toLinear(c.r) + 0.7152 * toLinear(c.g) + 0.0722 * toLinear(c.b) }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private static func toOklch(_ color: RGB) -> (l: Double, c: Double, h: Double) {
        let r = toLinear(color.r), g = toLinear(color.g), b = toLinear(color.b)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let lightness = 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s
        let bb = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s
        let hue = atan2(bb, a) * 180 / Double.pi
        return (lightness, hypot(a, bb), hue < 0 ? hue + 360 : hue)
    }

    private static func oklchToLinear(l: Double, c: Double, h: Double) -> [Double] {
        let radians = h * Double.pi / 180
        let a = c * cos(radians), b = c * sin(radians)
        let l3 = pow(l + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m3 = pow(l - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s3 = pow(l - 0.0894841775 * a - 1.291485548 * b, 3)
        return [4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3,
                -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3,
                -0.0041960863 * l3 - 0.7034186147 * m3 + 1.707614701 * s3]
    }

    /// CSS Color 4 gamut mapping as color.ts does it: chroma halves toward the gamut, lightness and hue kept.
    private static func fromOklch(l: Double, c: Double, h: Double) -> RGB {
        let l = min(max(l, 0), 1)
        func inGamut(_ channels: [Double]) -> Bool { channels.allSatisfy { $0 >= -1e-4 && $0 <= 1 + 1e-4 } }
        var low = 0.0, high = max(c, 0)
        if !inGamut(oklchToLinear(l: l, c: high, h: h)) {
            for _ in 0..<24 {
                let middle = (low + high) / 2
                if inGamut(oklchToLinear(l: l, c: middle, h: h)) { low = middle } else { high = middle }
            }
            high = low
        }
        let linear = oklchToLinear(l: l, c: high, h: h).map { fromLinear(min(max($0, 0), 1)) }
        return RGB(r: min(max(linear[0], 0), 1), g: min(max(linear[1], 0), 1), b: min(max(linear[2], 0), 1))
    }
}
