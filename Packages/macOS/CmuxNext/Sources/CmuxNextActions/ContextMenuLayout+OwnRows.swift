/// Rows of the person's own actions (cmux.json `actions`) in a menu layout.
///
/// The app generates no row for one, so the layout is the only place that says which menu it is in and
/// where. The layout keeps that row while the action does not exist: settings apply before those
/// actions register at launch, and a person can take an action out for a while. Drawing asks whether it
/// exists each time a menu opens (``ContextMenuLayout/applied(to:own:)``), so the row leaves and comes
/// back with its action.
extension ContextMenuLayout {
    /// What the key of every own action starts with: its registry id is `cmuxConfig.<name>`. A
    /// repository's actions (`cmuxProject.<name>`) are not the person's and stay in the palette.
    public nonisolated static let ownPrefix = "cmuxConfig."

    public nonisolated static func isOwn(_ key: String) -> Bool { key.hasPrefix(ownPrefix) }

    /// The own actions this layout places, hidden ones too, in menu order, each once.
    public nonisolated var ownKeys: [String] {
        var keys: [String] = []
        func walk(_ nodes: [Node]) {
            for node in nodes {
                switch node {
                case .item(let key): if Self.isOwn(key), !keys.contains(key) { keys.append(key) }
                case .folder(_, _, let items): walk(items)
                case .separator: break
                }
            }
        }
        walk(items)
        return keys
    }

    /// The end of the run of own actions in `keys` that starts at `start` (`start` itself without one): a
    /// generated row goes after the own actions the person put under the row it follows, never between.
    nonisolated static func endOfOwnRows(from start: Int, in keys: [String]) -> Int {
        var end = start
        while end < keys.count, isOwn(keys[end]) { end += 1 }
        return end
    }
}
