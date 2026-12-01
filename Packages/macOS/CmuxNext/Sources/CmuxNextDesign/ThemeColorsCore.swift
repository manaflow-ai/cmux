/// One request for cmux-design-core's `theme.*` colour ops (`src/theme/colors`, pinned by `tests/theme_scope.rs`);
/// nil fields stay off the wire, so each op reads only its own.
nonisolated struct ThemeColorsRequest: Encodable, Hashable, Sendable {
    var fill: WireColor?, inks: [WireColor]?, isDark: Bool?, minimumOpacity: Double?, stored: String?

    func run<Reply: Decodable>(_ name: String, else fallback: @autoclosure () -> Reply) -> Reply {
        DesignCore.value("theme.\(name)", self, as: Reply.self, else: fallback())
    }
}
