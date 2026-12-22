public import CmuxNextSettings
import CmuxNextCompat

/// `workspace.changed` on `events.stream` (category `workspace`): what a list of workspaces shows changed, so a client
/// that draws one (a helper app's sidebar) reads `snapshot.get` again instead of polling. It carries no details, is
/// never replayed, and costs nothing while nobody follows it.
struct ControlWorkspaceEvents {
    static let name = "workspace.changed", category = "workspace"

    /// What a list shows: each window's workspaces, in order, and the one it shows; each workspace's name, unread
    /// count and agents' states. Not a tab's title or a terminal's size, which change many times a second.
    private struct Shown: Equatable {
        struct Window: Equatable { var id: String; var shown: String?; var workspaces: [String] }
        struct Workspace: Equatable { var id: String; var name: String; var title: String?; var unread: Int; var agents: [String] }
        var windows: [Window]
        var workspaces: [Workspace]

        init(_ topology: ControlTopology) {
            windows = topology.windows.map { Window(id: $0.id, shown: $0.workspaceID, workspaces: $0.visibleWorkspaceIDs ?? $0.workspaceIDs) }
            workspaces = topology.workspaces.map { workspace in
                Workspace(id: workspace.id, name: workspace.name, title: workspace.title, unread: workspace.unreadCount,
                          agents: workspace.screens.flatMap { $0.panes.flatMap { $0.tabs.compactMap(\.agentState) } })
            }
        }
    }

    /// What the followers were last told of; nil while nobody follows.
    private var told: Shown?

    /// `topology` was published: tells the followers when what a list shows differs from the last time.
    mutating func published(_ topology: ControlTopology, on events: ControlEventBus) {
        guard events.isFollowed(name: Self.name, category: Self.category) else { return told = nil }
        let shown = Shown(topology)
        guard shown != told else { return }
        told = shown
        events.publish(name: Self.name, category: Self.category, source: "app", payload: [:], retain: false)
    }
}

extension ControlSnapshotStore {
    /// Publishes what the App built from main-actor state now, and tells `workspace.changed`'s followers on `events` when
    /// a list of workspaces shows something else.
    public func publishRebuilt(topology: ControlTopology, settings: JSONValue?, tabSearch: ControlTabSearchFacts, events: ControlEventBus) {
        publish(rebuilt: true) { snapshot in
            snapshot.topology = topology
            snapshot.settings = settings
            snapshot.tabSearch = tabSearch
        }
        events.workspaces.withLock { $0.published(topology, on: events) }
    }
}
