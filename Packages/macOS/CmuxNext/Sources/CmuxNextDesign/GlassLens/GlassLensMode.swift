public import CmuxNextDesignTokens
/// How web glass surfaces bend the wallpaper behind them (plans/cmux-next/glass-lens-DESIGN.md):
/// the Debug Settings choice `glass.lens` (DEV and NIGHTLY), outside the settings schema until the
/// lens is promoted. `plain` (the default, the look before the lens) only blurs it, `lens` refracts
/// it at the rim, `spectrum` adds a chromatic split at the rim, `engine` draws the lens with the
/// glass engine (webviews/src/ui/glass/engine: Snell refraction, a pointer-lit rim, an adaptive
/// veil, motion response). Leo 2026-10-21: the lens is a toggle to see and feel before it is the
/// default.
public nonisolated enum GlassLensMode: String, Sendable, CaseIterable, Codable, TunableChoice {
    case lens
    case plain
    case spectrum
    case engine

    public var tunableTitle: String { lens().title }

    /// Debug Settings > Glass and Overlays > Liquid Glass; Release keeps `plain`, since its store never activates.
    public static let tunable = Tunable<GlassLensMode>.choice(
        "glass.lens", .glass, "Liquid Glass",
        help: "How web glass bends the wallpaper behind it: plain glass (default) only blurs it, lens refracts it at the rim, spectrum adds a chromatic split, the glass engine refracts it through a lit slab whose tint adapts to the wallpaper. Reduce Transparency and Low Power Mode draw plain glass.",
        default: .plain, code: "GlassLensMode.tunable")

    /// The mode pages draw: `plain` under Reduce Transparency or Low Power Mode, else this one.
    public func effective(reduceTransparency: Bool, lowPowerMode: Bool) -> GlassLensMode {
        lens(reduceTransparency: reduceTransparency, lowPowerMode: lowPowerMode).current
    }

    /// Whether pages refract a wallpaper still (the host feeds them one, `GlassBackdropFeed`).
    public var refracts: Bool { lens().refracts }

    /// The palette's Toggle Liquid Glass Lens: plain turns the lens on; lens, spectrum or the engine turn it off.
    public var lensToggled: GlassLensMode { lens().lensToggled }

    /// cmux-design-core `theme.glass_lens_mode` (`theme/colors/looks.rs`).
    private func lens(reduceTransparency: Bool = false, lowPowerMode: Bool = false) -> Lens {
        ThemeColorsRequest(stored: rawValue, reduceTransparency: reduceTransparency, lowPowerMode: lowPowerMode)
            .run("glass_lens_mode", else: Lens(current: self, title: rawValue, refracts: self != .plain, lensToggled: self))
    }

    private struct Lens: Decodable {
        let current: GlassLensMode, title: String, refracts: Bool, lensToggled: GlassLensMode
    }
}

extension GlassLensMode {
    /// The mode pages draw now: the `glass.lens` choice under the system's Reduce Transparency
    /// (or its Debug override) and Low Power Mode; `plain` (no lens, no wallpaper feed) while
    /// `appearance.liquidGlass` is off, where pages draw no glass at all (``WebTheme/glassOff``).
    @MainActor public static var current: GlassLensMode {
        current(store: .shared, reduceTransparency: .shared, lowPower: .system, liquidGlass: DesignSettings.shared.liquidGlass)
    }

    /// The mode pages draw from these sources; `liquidGlass` is `appearance.liquidGlass` (off: plain).
    @MainActor public static func current(store: TunableStore, reduceTransparency: ReduceTransparency,
                                          lowPower: LowPowerMode, liquidGlass: Bool = true) -> GlassLensMode {
        guard liquidGlass else { return .plain }
        return tunable.value(in: store).effective(reduceTransparency: reduceTransparency.isEnabled, lowPowerMode: lowPower.isEnabled)
    }

    /// Sets the `glass.lens` choice; the default removes the override.
    public static func choose(_ mode: GlassLensMode, in store: TunableStore = .shared) {
        if mode == tunable.defaultValue { store.reset([tunable.key]) } else { store.set(tunable.key, mode.tunableValue) }
    }
}
