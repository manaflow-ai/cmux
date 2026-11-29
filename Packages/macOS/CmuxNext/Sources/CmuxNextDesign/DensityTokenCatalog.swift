public import CoreGraphics
public import Foundation
import CmuxNextDesignTokens

/// Every value a density sets, as the Density Playground lists it (Lawrence 2026-11-17: "make a density playground cmd
/// shift p thing so i can fine tune every aspect of density, in terms of vertical and horizontal tabs, and also create
/// new densities"). Each entry is one key of ``DensityTokens/tokens`` (or the density's spacing or body text
/// size) with its group, label, range and step, and how to read its value when the density does not set it.
///
/// The catalog edits a density, never Debug Settings overrides: a tuned value is part of the density, saves to
/// `appearance.customDensities` and works in every build.
///
/// ```swift
/// let entry = DensityTokenCatalog.entry("sidebarRowGap")!
/// var mine = DensityPreset.cozy.tokens
/// mine = DensityTokenCatalog.setting(entry, to: 4, in: mine)   // tokens["sidebarRowGap"] == 4
/// DensityTokenCatalog.explicitValue(entry, in: mine)            // 4
/// ```
///
/// The table, its reads and its writes are cmux-design-core's (`tokens/density/catalog.rs`, the `tokens.density_*`
/// ops); the fallbacks that read live chrome metrics stay here, by key, since only Swift can read them.
public nonisolated struct DensityTokenCatalog: Sendable {
    public init() {}

    /// The playground's three groups.
    public enum Group: String, Sendable, CaseIterable, Hashable, Decodable {
        case verticalTabs
        case horizontalTabs
        case other

        /// The group's heading (English developer text, as every tunable label).
        public var title: String { DesignCore.value("tokens.density_group_title", ["group": rawValue], as: String.self, else: rawValue) }
    }

    /// What an entry stores.
    public enum Field: String, Sendable, Hashable, Decodable {
        /// `tokens[key]`.
        case token
        /// ``DensityTokens/spacing``.
        case spacing
        /// ``DensityTokens/fontSize`` (nil follows the density's level).
        case fontSize
    }

    /// How an entry's number reads.
    public enum Unit: String, Sendable, Hashable, Decodable {
        case points
        /// A multiplier ("1.10×").
        case factor
    }

    /// One tunable value of a density.
    public struct Entry: Sendable, Identifiable {
        /// The token name (`sidebarRowGap`), or `spacing` and `fontSize` for those two fields.
        public let key: String
        public let field: Field
        public let group: Group
        /// The subheading inside the group ("Sidebar rows", "Pane tab list").
        public let section: String
        public let label: String
        public let help: String
        public let range: ClosedRange<Double>
        public let step: Double
        public let unit: Unit
        /// The value chrome draws when the density does not set this token, in unscaled points (Interface Size
        /// divided out). Nil when only a module above Design can read it: the app supplies those
        /// (``DensityTokenCatalog/entries(fallbacks:)``).
        public var fallback: (@MainActor @Sendable () -> CGFloat)?

        public var id: String { key }

        fileprivate init(_ wire: Wire) {
            key = wire.key
            field = wire.field
            group = wire.group
            section = wire.section
            label = wire.label
            help = wire.help
            range = wire.rangeLower...wire.rangeUpper
            step = wire.step
            unit = wire.unit
            switch wire.fallback.kind {
            case "constant":
                let value = CGFloat(wire.fallback.value ?? 0)
                fallback = { value }
            case "derived": fallback = DensityTokenCatalog.derived[wire.key]
            default: fallback = nil
            }
        }
    }

    /// An entry as `tokens.density_entries` sends it.
    fileprivate struct Wire: Decodable, Sendable {
        struct Fallback: Decodable, Sendable {
            let kind: String
            let value: Double?
        }

        let key: String
        let group: Group
        let section: String
        let label: String
        let help: String
        let rangeLower: Double
        let rangeUpper: Double
        let step: Double
        let unit: Unit
        let field: Field
        let fallback: Fallback
    }

    // MARK: Reading and writing

    /// The value `density` sets for `entry`, nil when it derives it (a token it does not set, or no `fontSize`).
    public static func explicitValue(_ entry: Entry, in density: DensityTokens) -> Double? {
        run("tokens.density_explicit_value", KeyDensity(key: entry.key, density: density), else: nil)
    }

    /// The value `entry` has at `density`: its own when set, else what chrome derives for it at that density
    /// (`scoped` runs `entry.fallback` with `density` as ``DensityTokens/scoped``), else the token of the built-in it
    /// was made from, else nil.
    @MainActor public static func value(_ entry: Entry, in density: DensityTokens,
                                        scoped: (_ fallback: @MainActor () -> CGFloat) -> CGFloat) -> Double? {
        // The fallback reads live chrome, so Swift runs it (a pure read) and the core uses it only when the density
        // leaves the value unset, dividing Interface Size out.
        let fallback = entry.fallback.map { Double(scoped($0)) }
        return run("tokens.density_value", ValueRequest(key: entry.key, density: density, fallback: fallback,
                                                        interfaceScale: Double(Metrics.scale(1))), else: nil)
    }

    /// `density` with `entry` set to `value`, clamped into the entry's range and snapped to its step's grid.
    public static func setting(_ entry: Entry, to value: Double, in density: DensityTokens) -> DensityTokens {
        // JSON has no infinity or NaN, so a non-finite value (which changes nothing) never crosses.
        guard value.isFinite else { return density }
        return run("tokens.density_setting", SettingRequest(key: entry.key, value: value, density: density), else: density)
    }

    /// `density` with `entry` back at `base`'s: `base`'s own value, or unset when `base` derives it.
    public static func resetting(_ entry: Entry, in density: DensityTokens, to base: DensityTokens) -> DensityTokens {
        run("tokens.density_resetting", KeyDensityBase(key: entry.key, density: density, base: base), else: density)
    }

    /// `density` with every value back at `base`'s, keeping its own id, name and origin.
    public static func resettingAll(_ density: DensityTokens, to base: DensityTokens) -> DensityTokens {
        run("tokens.density_resetting_all", DensityBase(density: density, base: base), else: density)
    }

    /// Whether `entry` differs between `density` and `base` (by what each sets, so a value set equal to the derived
    /// one is not a change).
    public static func differs(_ entry: Entry, _ density: DensityTokens, from base: DensityTokens) -> Bool {
        run("tokens.density_differs", KeyDensityBase(key: entry.key, density: density, base: base), else: false)
    }

    /// The built-in `density` was made from (itself for a built-in), the base its values reset to; Default when it
    /// names none.
    public static func base(of density: DensityTokens) -> DensityTokens {
        run("tokens.density_base", ["density": density], else: DensityPreset.cozy.tokens)
    }

    // MARK: The entries

    /// A module's fallbacks by key: what it draws for each value a density does not set.
    public typealias Fallbacks = [String: @MainActor @Sendable () -> CGFloat]

    /// Every entry, in the playground's order, with the modules' `fallbacks` (by key) filled in for entries Design
    /// cannot read (the sidebar's, the tab strip's and the omnibar's).
    public static func entries(fallbacks: [Fallbacks] = []) -> [Entry] {
        all.map { entry in
            var entry = entry
            if let fallback = fallbacks.lazy.compactMap({ $0[entry.key] }).first { entry.fallback = fallback }
            return entry
        }
    }

    /// The entry for `key`.
    public static func entry(_ key: String) -> Entry? { all.first { $0.key == key } }

    /// The token keys the app reads from a density that the playground does not list: internal flags and ratios
    /// a person should not tune by hand (`densityScale` scales a preset; baselines are font-metric ratios).
    public static let unlistedKeys: Set<String> = Set(DesignCore.value("tokens.density_unlisted_keys", as: [String].self, else: []))

    /// Every entry, in order: vertical tabs, horizontal tabs, other.
    public static let all: [Entry] = DesignCore.value("tokens.density_entries", as: [Wire].self, else: []).map { Entry($0) }

    // MARK: Live fallbacks

    private static func metric(_ tunable: MetricTunable) -> @MainActor @Sendable () -> CGFloat { { tunable.value } }

    /// What chrome draws for each entry the core marks `derived`: live metrics only Swift reads.
    private static let derived: Fallbacks = [
        "sidebarRowHeight": metric(MetricTunables.sidebarRowHeight),
        "sidebarGlyphInk": { Metrics.tabIconSize * 11 / 16 },
        "sidebarTitleSize": { Typography.sidebarTitleSize(Metrics.tokens) },
        "sidebarHeaderHeight": metric(MetricTunables.sidebarHeaderHeight),
        "sidebarWidth": metric(MetricTunables.sidebarWidth),
        "browserRowHeight": { Metrics.tabHeight },
        "browserRowGap": { Metrics.browserRowGap ?? max(0, (Metrics.tabStripHeight - Metrics.tabHeight) / 2) },
        "tabStripEndGap": { Metrics.tabStripEndGap },
        "tabGap": { Metrics.tabBackgroundInset * 2 },
        "tabMinActiveWidth": metric(MetricTunables.tabMinActiveWidth),
        "tabMinInactiveWidth": { Metrics.tabMinInactiveWidth },
        "tabMaxWidth": metric(MetricTunables.tabMaxWidth),
        "tabPinnedWidth": metric(MetricTunables.tabPinnedWidth),
        "tabCornerRadius": { Metrics.tabCornerRadius },
        "tabIconLeading": { Metrics.tabContentLeadingInset },
        "tabIconSize": { Metrics.tabIconSize },
        "tabTitleSize": { Typography.tabTitleSize(Metrics.tokens) },
        "tabCloseSize": { BrowserChromeTuning.value(.closeSize) },
        "tabCloseGlyphSize": { BrowserChromeTuning.value(.closeInk) },
        "tabCloseCornerRadius": { BrowserChromeTuning.value(.closeCorner) },
        "tabTrailingInset": { BrowserChromeTuning.value(.closeTrailing) },
        "toolbarGlyphSize": { Metrics.toolbarGlyphSize },
        "paletteRowHeight": metric(MetricTunables.paletteRowHeight),
        "paletteSearchHeight": metric(MetricTunables.paletteSearchHeight),
        "paletteWidth": metric(MetricTunables.paletteWidth),
        "chatTextScale": { Typography.pageChatTextScale },
        "homeTextScale": { Typography.homeChatDensityScale },
        "titlebarHeight": metric(MetricTunables.titlebarHeight),
        "panePadding": { Metrics.densityPanePadding },
        "panelCornerRadius": { Metrics.panelCornerRadius },
        "itemCornerRadius": { Metrics.itemCornerRadius },
        "controlHeight": metric(MetricTunables.controlHeight),
        "iconSize": metric(MetricTunables.iconSize),
        "smallIconSize": metric(MetricTunables.smallIconSize),
    ]

    // MARK: The ops

    private struct KeyDensity: Encodable {
        let key: String
        let density: DensityTokens
    }

    private struct KeyDensityBase: Encodable {
        let key: String
        let density: DensityTokens
        let base: DensityTokens
    }

    private struct DensityBase: Encodable {
        let density: DensityTokens
        let base: DensityTokens
    }

    private struct ValueRequest: Encodable {
        let key: String
        let density: DensityTokens
        let fallback: Double?
        let interfaceScale: Double
    }

    private struct SettingRequest: Encodable {
        let key: String
        let value: Double
        let density: DensityTokens
    }

    /// A catalog op: cold (the playground and theme-file loads), so it runs each time. A failure (a CCmuxAppFFI pin
    /// without the op) stops debug builds and answers `fallback` in Release: no value, or the density unchanged.
    private static func run<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, else fallback: @autoclosure () -> Reply
    ) -> Reply {
        DesignCore.value(op, request, else: fallback())
    }
}
