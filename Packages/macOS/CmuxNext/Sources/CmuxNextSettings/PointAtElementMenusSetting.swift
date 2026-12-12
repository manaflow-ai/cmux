/// `developerTools.pointAtElement` in cmux-next.json: whether right-click menus offer Point at Element… (the
/// agent chat's own menu, and the native tab, pane, workspace row and sidebar item menus). Off by default, a
/// developer feature in Settings > Developer and the Command Palette's settings toggles (Leo 2026-12-10: "we
/// should prob just flag the point at element in context menus as a dev feature and have it normally off").
/// The palette, the keyboard shortcut and the CLI keep Point at Element either way.
///
/// Read from the snapshot's document, not stored: only a literal `true` turns it on.
public nonisolated struct PointAtElementMenusSetting: Sendable {
    // `configPath` and `fallback` (off) are generated from schemas/settings/source/developer-tools.json.

    /// Makes the value from its parts.
    public init() {}

    /// The value in `root`: on only for a literal `true`.
    public func value(in root: JSONValue) -> Bool {
        root.value(at: Self.configPath)?.boolValue ?? Self.fallback
    }
}
