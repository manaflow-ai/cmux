/// A Settings tab in a workspace of a window: its tab id (a daemon page tab, or an app-only tab's key) and the
/// machine that holds it (nil: an app-only tab).
public struct SettingsTabPlace: Equatable, Sendable {
    public var workspace: String
    public var tab: String
    public var machine: String?

    public init(workspace: String, tab: String, machine: String?) {
        self.workspace = workspace
        self.tab = tab
        self.machine = machine
    }
}

/// What opening Settings in the shown workspace does with the window's Settings tabs. The window keeps one
/// Settings tab (a second workspace's Cmd-, once opened a second one), and it opens where the person is.
public enum SettingsTabMove: Equatable, Sendable {
    /// The shown workspace holds the tab (it is selected there), or the window has none (one opens here).
    case none
    /// These tabs in other workspaces close, so the tab opens in the shown workspace.
    case close([SettingsTabPlace])
    /// A tab holds edits a close would lose: that workspace is shown instead.
    case reveal(workspace: String)

    public static func decide(shown: String?, places: [SettingsTabPlace],
                              holdsEdits: (SettingsTabPlace) -> Bool) -> SettingsTabMove {
        var unique: [SettingsTabPlace] = []
        for place in places where !unique.contains(place) { unique.append(place) }
        if let shown, unique.contains(where: { $0.workspace == shown }) { return .none }
        if let kept = unique.first(where: holdsEdits) { return .reveal(workspace: kept.workspace) }
        return unique.isEmpty ? .none : .close(unique)
    }
}
