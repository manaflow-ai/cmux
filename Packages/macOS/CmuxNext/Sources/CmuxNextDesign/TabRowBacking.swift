public import AppKit
public import CmuxTheme
public import CmuxNextDesignTokens

/// The tab row's backing in a see-through window (a `background-opacity` under 1, or a background picture) under
/// two-tone or gooey tabs: the theme's surface laid over the window's tint under the whole row (the frame, the labels,
/// the selected folder and the gooey blob alike), at the least alpha that keeps the unselected labels at
/// ``ThemeTokens/minimumMarkContrast`` and the selected one at ``ThemeTokens/minimumTextContrast`` over a black and a
/// white desktop, and never more contrast than the theme has opaque. One alpha for the whole row, so the frame's ink
/// share sits over the same surface as the card and the selected tab reads one theme step from the frame on every
/// background, as in an opaque window. 0 in an opaque window and wherever the bare tint already reads.
///
/// Before, the row had nothing of its own: at 0.6 opacity the windows behind showed through under the titles, and the
/// selected folder and the gooey blob were holes in the shade that showed the desktop (a blue-grey card over a blue
/// desktop, the picture's colors over a picture). Leo, 2026-11-23: "proper contrast that is only as contrasty as
/// necessary and probably not much more to not [mess] up themes and bgs".
///
/// Rust decides (`tokens.frame_tone_row_backing`, cmux-design-core `tokens/frame_tone.rs`); ``fit(_:)`` mirrors it
/// for an app FFI pin that predates the op (the pin follows the Rust one release behind).
public nonisolated struct TabRowBacking: Decodable, Hashable, Sendable {
    /// The surface's alpha over the window's tint.
    public let alpha: Double
    /// The surface's whole coverage under the row (tint and backing).
    public let coverage: Double
    /// The unselected labels' contrast fitted to.
    public let target: Double
    /// The selected label's contrast fitted to.
    public let selectedTarget: Double
    /// The unselected labels' least contrast over every desktop at the bare tint, and with the backing.
    public let before: Double
    public let after: Double
    /// The selected label's, likewise.
    public let beforeSelected: Double
    public let afterSelected: Double

    /// The darkest and the lightest desktop a see-through window may show: a fit to both reads over any.
    public static let desktops: [ThemeRGB] = [ThemeRGB(red: 0, green: 0, blue: 0), ThemeRGB(red: 1, green: 1, blue: 1)]
    /// The coverage grid (``CardMaterial``'s 1% steps).
    public static let step = 0.01

    /// What the backing is fitted to (Rust's `RowBackingInput`).
    public struct Input: Codable, Hashable, Sendable {
        public var surface: ThemeRGB
        public var ink: ThemeRGB
        public var label: ThemeRGB
        public var selectedLabel: ThemeRGB
        public var windowTint: Double
        public var frameShade: Double
        public var minimum: Double
        public var selectedMinimum: Double

        public init(surface: ThemeRGB, ink: ThemeRGB, label: ThemeRGB, selectedLabel: ThemeRGB, windowTint: Double,
                    frameShade: Double, minimum: Double = ThemeTokens.minimumMarkContrast,
                    selectedMinimum: Double = ThemeTokens.minimumTextContrast) {
            (self.surface, self.ink, self.label, self.selectedLabel) = (surface, ink, label, selectedLabel)
            (self.windowTint, self.frameShade, self.minimum, self.selectedMinimum) = (windowTint, frameShade, minimum, selectedMinimum)
        }

        /// For `tokens`' theme over a window tint of `windowTint` under a frame shade of `frameShade`.
        public init(_ tokens: ThemeTokens, ink: ThemeRGB, windowTint: Double, frameShade: Double) {
            self.init(surface: tokens.surfaceBackground, ink: ink, label: tokens.textSecondary, selectedLabel: tokens.textPrimary,
                      windowTint: windowTint, frameShade: frameShade)
        }

        private enum CodingKeys: String, CodingKey {
            case surface, ink, label, selectedLabel, windowTint, frameShade, minimum, selectedMinimum
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(Wire(surface), forKey: .surface)
            try c.encode(Wire(ink), forKey: .ink)
            try c.encode(Wire(label), forKey: .label)
            try c.encode(Wire(selectedLabel), forKey: .selectedLabel)
            try c.encode(windowTint, forKey: .windowTint)
            try c.encode(frameShade, forKey: .frameShade)
            try c.encode(minimum, forKey: .minimum)
            try c.encode(selectedMinimum, forKey: .selectedMinimum)
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(surface: try c.decode(Wire.self, forKey: .surface).rgb, ink: try c.decode(Wire.self, forKey: .ink).rgb,
                      label: try c.decode(Wire.self, forKey: .label).rgb,
                      selectedLabel: try c.decode(Wire.self, forKey: .selectedLabel).rgb,
                      windowTint: try c.decode(Double.self, forKey: .windowTint),
                      frameShade: try c.decode(Double.self, forKey: .frameShade),
                      minimum: try c.decode(Double.self, forKey: .minimum),
                      selectedMinimum: try c.decode(Double.self, forKey: .selectedMinimum))
        }
    }

    private struct Wire: Codable {
        let r: Double, g: Double, b: Double, a: Double
        init(_ c: ThemeRGB) { (r, g, b, a) = (c.red, c.green, c.blue, c.alpha) }
        var rgb: ThemeRGB { ThemeRGB(red: r, green: g, blue: b, alpha: a) }
    }

    /// The least contrast the unselected labels (on the frame: the ink at the frame shade over the surface) and the
    /// selected one (on the card: the surface alone) keep at `coverage` of the surface over each desktop.
    public static func labelContrasts(_ input: Input, coverage: Double) -> (unselected: Double, selected: Double) {
        let surface = input.surface.withAlpha(1), ink = input.ink.withAlpha(min(1, max(0, input.frameShade)))
        var result = (unselected: Double.infinity, selected: Double.infinity)
        for desktop in desktops {
            let card = surface.withAlpha(min(1, max(0, coverage))).composited(over: desktop)
            let frame = ink.composited(over: card)
            result.unselected = min(result.unselected, input.label.composited(over: frame).contrast(with: frame))
            result.selected = min(result.selected, input.selectedLabel.composited(over: card).contrast(with: card))
        }
        return result
    }

    /// The Swift mirror of `frame_tone::row_backing`.
    public static func fit(_ input: Input) -> TabRowBacking {
        let tint = min(1, max(0, input.windowTint))
        let opaque = labelContrasts(input, coverage: 1)
        let targets = (min(input.minimum, opaque.unselected), min(input.selectedMinimum, opaque.selected))
        func reads(_ coverage: Double) -> Bool {
            let c = labelContrasts(input, coverage: coverage)
            return min(c.unselected / targets.0, c.selected / targets.1) >= 1
        }
        var coverage = tint
        if !reads(tint) {
            var index = Int((tint / step).rounded(.down)) + 1
            while true {
                coverage = min(1, Double(index) * step)
                if coverage >= 1 || reads(coverage) { break }
                index += 1
            }
        }
        let before = labelContrasts(input, coverage: tint), after = labelContrasts(input, coverage: coverage)
        return TabRowBacking(alpha: FrameTone.wash(rung: coverage, over: tint), coverage: coverage, target: targets.0,
                             selectedTarget: targets.1, before: before.unselected, after: after.unselected,
                             beforeSelected: before.selected, afterSelected: after.selected)
    }

    /// Rust's answer (`tokens.frame_tone_row_backing`), else ``fit(_:)``; kept per distinct input.
    @MainActor public static func resolve(_ input: Input) -> TabRowBacking {
        if let kept = cache[input] { return kept }
        let backing = (try? DesignCore.call("tokens.frame_tone_row_backing", input, as: TabRowBacking.self)) ?? fit(input)
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        cache[input] = backing
        return backing
    }

    @MainActor private static var cache: [Input: TabRowBacking] = [:]

    /// Whether the variants that own the row's look are on: two-tone (`appearance.titleAreaTone` Subtle Tone) or the
    /// gooey tabs. Off (the defaults), a see-through window's tab row is unchanged.
    @MainActor public static var variantOn: Bool {
        DesignSettings.shared.titleAreaTone == .subtleTone || DesignSettings.shared.gooeyTabs.isOn
    }

    /// The backing for a tab row painted with `tokens` in the active scope's window; nil when it draws nothing (the
    /// variants off, an opaque window, Reduce Transparency, or a tint that already reads).
    @MainActor public static func current(_ tokens: ThemeTokens) -> TabRowBacking? {
        guard variantOn else { return nil }
        let backdrop = WindowBackdrop.current(tokens, reduceTransparency: ReduceTransparency.shared.isEnabled)
        guard !backdrop.isOpaque else { return nil }
        // `Metrics.chromeFrameInk`, as theme colors: the primary text under Subtle Tone's ink frame, else black.
        let ink = Metrics.drawsInkFrame ? tokens.textPrimary.withAlpha(1) : ThemeRGB(red: 0, green: 0, blue: 0)
        let shade = Double(Metrics.mainPaneChromeShade(isDark: tokens.isDark, tokens: tokens))
        let backing = resolve(Input(tokens, ink: ink, windowTint: backdrop.tintOpacity, frameShade: shade))
        return backing.alpha > 0 ? backing : nil
    }
}
