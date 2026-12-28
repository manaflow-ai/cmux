import AppKit
import CmuxNextDesign

/// Per-list cache of resolved `NSGradient` and hairline stroke colors for vertical tab glass tints
/// and group header rims, avoiding per-row OKLCH conversions, sRGB color-space bridging, white
/// blending, and `NSGradient` allocations during 120 Hz scroll and hover redraws.
@MainActor
struct VerticalTabGlassGradientCache {
    struct TabGlassKey: Hashable {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: CGFloat
    }

    struct TabGlassPaint {
        let gradient: NSGradient?
        let stroke: NSColor
    }

    struct RimKey: Hashable {
        let topRed: Double
        let topGreen: Double
        let topBlue: Double
        let topAlpha: Double
        let bottomRed: Double
        let bottomGreen: Double
        let bottomBlue: Double
        let bottomAlpha: Double
    }

    static let maxTabGlassEntries = 64
    static let maxRimEntries = 8

    private(set) var tabGlassEntries: [TabGlassKey: TabGlassPaint] = [:]
    private(set) var rimGradientEntries: [RimKey: NSGradient] = [:]

    mutating func tabGlass(for token: GroupColor, tokens: ThemeTokens, alpha: CGFloat) -> TabGlassPaint {
        let swatch = token.swatchRGB(tokens)
        let key = TabGlassKey(red: swatch.red, green: swatch.green, blue: swatch.blue, alpha: alpha)
        if let cached = tabGlassEntries[key] {
            return cached
        }
        let raw = token.glassRGB(tokens: tokens).nsColor
        let color = raw.usingColorSpace(.sRGB) ?? raw
        let lit = color.blended(withFraction: 0.45, of: .white) ?? color
        let gradient = NSGradient(
            colors: [
                lit.withAlphaComponent(min(1, alpha * 1.9)),
                color.withAlphaComponent(min(1, alpha * 1.35)),
                color.withAlphaComponent(alpha * 0.75),
            ],
            atLocations: [0, 0.08, 1],
            colorSpace: .sRGB
        )
        let paint = TabGlassPaint(gradient: gradient, stroke: color.withAlphaComponent(min(1, alpha * 1.6)))
        if tabGlassEntries.count >= Self.maxTabGlassEntries {
            tabGlassEntries.removeAll(keepingCapacity: true)
        }
        tabGlassEntries[key] = paint
        return paint
    }

    mutating func groupRimGradient(isDark: Bool) -> NSGradient? {
        let look = FloatingGlassStyle.group.look(isDark: isDark)
        let key = RimKey(
            topRed: look.rimTop.red, topGreen: look.rimTop.green, topBlue: look.rimTop.blue, topAlpha: look.rimTop.alpha,
            bottomRed: look.rimBottom.red, bottomGreen: look.rimBottom.green, bottomBlue: look.rimBottom.blue, bottomAlpha: look.rimBottom.alpha
        )
        if let cached = rimGradientEntries[key] {
            return cached
        }
        guard let gradient = NSGradient(starting: look.rimTop.nsColor, ending: look.rimBottom.nsColor) else {
            return nil
        }
        if rimGradientEntries.count >= Self.maxRimEntries {
            rimGradientEntries.removeAll(keepingCapacity: true)
        }
        rimGradientEntries[key] = gradient
        return gradient
    }
}
