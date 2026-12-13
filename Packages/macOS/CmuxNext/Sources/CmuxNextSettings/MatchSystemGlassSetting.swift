import Foundation

/// `appearance.matchSystemGlass` in cmux.json: on by default (Leo 2026-12-13: "it hsould be able to jsut inherit
/// those by default, switchable if desired"). On, the floating glass that would take the theme's tint draws the
/// system's own material untinted (``DesignSettings/matchSystemGlass``); off, the theme's tint.
public nonisolated struct MatchSystemGlassSetting: Sendable {
    // `configPath` and `fallback` (on) are generated from schemas/settings/source/appearance.json.

    public init() {}

    public func value(in root: JSONValue) -> Bool {
        root.value(at: Self.configPath)?.boolValue ?? Self.fallback
    }
}
