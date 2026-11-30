public import CmuxTheme

/// The theme colour rules live in cmux-design-core (`theme.*`, cmux-tui/crates/cmux-design-core/src/theme/colors,
/// pinned by `tests/theme_scope.rs`): card material, attention look, glass lens mode, overlay material, group ink,
/// machine colour picks. One request shape carries every op's facts; nil fields stay off the wire, so each op reads
/// only its own.
nonisolated struct ThemeColorsRequest: Encodable, Hashable, Sendable {
    var fill: WireColor?
    var inks: [WireColor]?
    var isDark: Bool?
    var minimumOpacity: Double?
    var stored: String?
    var reduceTransparency: Bool?
    var lowPowerMode: Bool?
    var liquidGlass: Bool?
    var liquidGlassAvailable: Bool?
    var systemReduceTransparency: Bool?
    var entries: [String: String]?

    /// One run of `theme.NAME`; a failure answers `fallback` (``DesignCore/value(_:_:as:else:)``).
    func run<Reply: Decodable>(_ name: String, else fallback: @autoclosure () -> Reply) -> Reply {
        DesignCore.value("theme.\(name)", self, as: Reply.self, else: fallback())
    }
}
