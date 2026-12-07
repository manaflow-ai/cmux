/// `ui.haptics.dragReorder` in cmux-next.json: whether dragging to reorder items (sidebar
/// workspaces, pinned rows, tabs, spaces, the model picker and other reorderable lists) plays
/// a light trackpad tick each time the live drop slot moves. On by default.
///
/// Read from the snapshot's document, not stored: only a literal `false` turns it off.
public nonisolated struct DragReorderHapticsSetting: Sendable {
    // `configPath` and `fallback` (on) are generated from schemas/settings/source/motion.json.

    /// Makes the value from its parts.
    public init() {}

    /// The value in `root`: off only for a literal `false`.
    public func value(in root: JSONValue) -> Bool {
        root.value(at: Self.configPath)?.boolValue ?? Self.fallback
    }
}
