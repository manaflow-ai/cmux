public import CmuxNextDaemon
import CmuxNextSettings

/// What ``AgentPaneLinkPlaces`` lists and how it names one workspace's places.
extension AgentPaneLinkPlaces {
    /// One workspace, pane or tab as a chip names it.
    public nonisolated struct Place: Hashable, Sendable {
        public enum Kind: String, Sendable { case workspace, pane, tab }
        /// `ws_…`, `pane_…` or `tab_…`.
        public var id: String
        public var kind: Kind
        public var title: String
        /// The machine it is on, nil for this Mac.
        public var host: String?
        /// A pane's or tab's workspace, by its title.
        public var workspace: String?

        public init(id: String, kind: Kind, title: String, host: String? = nil, workspace: String? = nil) {
            self.id = id
            self.kind = kind
            self.title = title
            self.host = host
            self.workspace = workspace
        }

        var json: CmuxNextSettings.JSONValue {
            var object: [String: CmuxNextSettings.JSONValue] = ["id": .string(id), "kind": .string(kind.rawValue), "title": .string(title)]
            if let host { object["host"] = .string(host) }
            if let workspace { object["workspace"] = .string(workspace) }
            return .object(object)
        }
    }

    /// The names the person sees (review of #38166, F4): a workspace as its sidebar row and title bar
    /// name it (an unnamed one by its front tab), a tab as its strip names it (an agent chat by its
    /// chat's title, a page by its page's, never the `about:blank` its record carries). The App passes
    /// the sidebar's sources (`shownWorkspaceName`, `SidebarBridge.tabTitle`); ``records`` reads the
    /// records alone.
    public struct Titles {
        public var workspace: @MainActor (WorkspaceModel) -> String
        /// A tab's name in its workspace, made once per workspace's places (the sidebar's rule reads live stores).
        public var tabs: @MainActor () -> (WorkspaceModel, TabModel) -> String

        public init(workspace: @escaping @MainActor (WorkspaceModel) -> String,
                    tabs: @escaping @MainActor () -> (WorkspaceModel, TabModel) -> String) {
            self.workspace = workspace
            self.tabs = tabs
        }

        /// The records' own names (tests): an unnamed workspace by its front tab's record.
        public static var records: Titles {
            Titles(workspace: { workspace in
                let front = workspace.screens.flatMap(\.panes).first.flatMap { AgentPaneLinkPlaces.frontTab(of: $0) }?.displayTitle
                return workspace.isUnnamed ? (front.flatMap { $0.isEmpty ? nil : $0 } ?? workspace.displayName) : workspace.displayName
            }, tabs: { { _, tab in tab.displayTitle } })
        }
    }

    /// The places of `new` whose title, host or workspace name differ from `old`'s, when the two
    /// lists hold the same places in the same order; nil when a place came, went or moved.
    static func renamed(from old: [[Place]], to new: [[Place]]) -> [Place]? {
        guard old.count == new.count else { return nil }
        var renamed: [Place] = []
        for (before, after) in zip(old, new) where before != after {
            guard before.count == after.count else { return nil }
            for (was, now) in zip(before, after) where was != now {
                guard was.id == now.id, was.kind == now.kind else { return nil }
                renamed.append(now)
            }
        }
        return renamed
    }

    /// The places of `workspace` on machine `host`, named by `titles`: the workspace by its shown name, a
    /// pane by its name or the tab it opens on, a tab by its shown title. An item with no resource id (an
    /// older daemon) or no name names no link and is left out.
    static func places(of workspace: WorkspaceModel, host: String?, titles: Titles = .records) -> [Place] {
        var places: [Place] = []
        let tabTitle = titles.tabs()
        let name = titles.workspace(workspace)
        if let id = workspace.resourceID?.rawValue, !name.isEmpty {
            places.append(Place(id: id, kind: .workspace, title: name, host: host))
        }
        for pane in workspace.screens.flatMap(\.panes) {
            let title = pane.name.flatMap { $0.isEmpty ? nil : $0 } ?? Self.frontTab(of: pane).map { tabTitle(workspace, $0) } ?? ""
            if let id = pane.resourceID?.rawValue, !title.isEmpty {
                places.append(Place(id: id, kind: .pane, title: title, host: host, workspace: name))
            }
            for tab in pane.tabs {
                guard let id = tab.resourceID?.rawValue else { continue }
                let title = tabTitle(workspace, tab)
                if !title.isEmpty { places.append(Place(id: id, kind: .tab, title: title, host: host, workspace: name)) }
            }
            if places.count >= maximumPlaces { break }
        }
        return places
    }

    /// The tab `pane` opens on (the daemon's default), else its first.
    static func frontTab(of pane: PaneModel) -> TabModel? {
        pane.tabs.enumerated().first { $0.offset == pane.defaultTabIndex }?.element ?? pane.tabs.first
    }
}

extension AgentPageEvent {
    /// The places a cmux link can name (`linkPlaces`): `[{id, kind, title, host?, workspace?}]`.
    static func linkPlaces(_ places: [AgentPaneLinkPlaces.Place]) -> AgentPageEvent {
        AgentPageEvent(kind: "linkPlaces", value: .array(places.map(\.json)))
    }

    /// Places renamed since the page's last push (`linkPlacesChanged`), in the same shape: the page
    /// updates the places it holds and keeps every other one.
    static func linkPlacesChanged(_ places: [AgentPaneLinkPlaces.Place]) -> AgentPageEvent {
        AgentPageEvent(kind: "linkPlacesChanged", value: .array(places.map(\.json)))
    }
}
