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
        let topWhite: Double
        let topAlpha: Double
        let bottomWhite: Double
        let bottomAlpha: Double
    }

    static let maxTabGlassEntries = 64
    static let maxRimEntries = 8

    private let tabGlassCapacity: Int
    private let rimCapacity: Int
    private(set) var tabGlassEntries: [TabGlassKey: TabGlassPaint] = [:]
    private var tabGlassOrder: [TabGlassKey] = []
    private(set) var rimGradientEntries: [RimKey: NSGradient] = [:]
    private var rimOrder: [RimKey] = []
    private(set) var tabGlassMissCount = 0
    private(set) var rimMissCount = 0

    init(maxTabGlassEntries: Int = VerticalTabGlassGradientCache.maxTabGlassEntries,
         maxRimEntries: Int = VerticalTabGlassGradientCache.maxRimEntries) {
        self.tabGlassCapacity = max(1, maxTabGlassEntries)
        self.rimCapacity = max(1, maxRimEntries)
    }

    mutating func tabGlass(for token: GroupColor, tokens: ThemeTokens, alpha: CGFloat) -> TabGlassPaint {
        let swatch = token.swatchRGB(tokens)
        let key = TabGlassKey(red: swatch.red, green: swatch.green, blue: swatch.blue, alpha: alpha)
        if let cached = tabGlassEntries[key] {
            return cached
        }
        tabGlassMissCount += 1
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
        if tabGlassOrder.count >= tabGlassCapacity {
            let evicted = tabGlassOrder.removeFirst()
            tabGlassEntries.removeValue(forKey: evicted)
        }
        tabGlassOrder.append(key)
        tabGlassEntries[key] = paint
        return paint
    }

    mutating func groupRimGradient(isDark: Bool) -> NSGradient? {
        let look = FloatingGlassStyle.group.look(isDark: isDark)
        let key = RimKey(
            topWhite: look.rimTop.white, topAlpha: look.rimTop.alpha,
            bottomWhite: look.rimBottom.white, bottomAlpha: look.rimBottom.alpha
        )
        if let cached = rimGradientEntries[key] {
            return cached
        }
        rimMissCount += 1
        guard let gradient = NSGradient(starting: look.rimTop.nsColor, ending: look.rimBottom.nsColor) else {
            return nil
        }
        if rimOrder.count >= rimCapacity {
            let evicted = rimOrder.removeFirst()
            rimGradientEntries.removeValue(forKey: evicted)
        }
        rimOrder.append(key)
        rimGradientEntries[key] = gradient
        return gradient
    }
}
