import CmuxNextSettings
import Foundation

/// The window / workspace / pane / tab tree as the control socket reports
/// it, mapped by the App from the daemon mirror and window state. Ids are
/// the durable string ids the CLI uses; handles are the daemon's
/// session-scoped handles, for commands.
public struct ControlTopology: Sendable, Hashable {
    /// The store applied a live snapshot (`DaemonStore.isLoaded`). Targets resolve against it; what the socket
    /// reports as loaded is ``isReady``.
    public var isLoaded = false
    /// The tree is still the daemon's launch snapshot, drawn before connecting (`DaemonStore.isProvisional`): its
    /// panes and tabs may not exist in the daemon yet, so `snapshot.get` reports neither loaded nor connected.
    public var isProvisional = false
    /// The launch layout may still retire a pane this tree lists: Home's dock move is not applied yet (the app's
    /// `HomeDockSettle`). `snapshot.get` reports `loaded: false` and `settling: true`, and the router holds the
    /// methods that act on a pane until it ends (`ControlRouter.settledLayout`).
    public var isSettling = false
    /// `connecting`, `connected`, `disconnected`, or `failed`.
    public var daemonState = "connecting"
    /// Why the first daemon connection has not succeeded, once the startup
    /// deadline passed (nil while connecting normally or once connected).
    public var daemonFailure: String?
    public var windows: [ControlWindowInfo] = []
    public var workspaceGroups: [ControlWorkspaceGroupInfo] = []
    public var workspaces: [ControlWorkspaceInfo] = [] {
        didSet { index = nil }
    }
    private var index: ControlTopologyIndex?
    public var focus = ControlFocus()
    /// `DaemonStore.appliedSequence` when this topology was built: every
    /// daemon event up to it is reflected. Compat reads wait for it to pass
    /// a write's barrier instead of refetching the tree.
    public var daemonSequence: UInt64 = 0
    /// Every session the app knows (plans/cmux-next/data-model.md 1.1):
    /// the home session first, then each connected remote session.
    public var sessions: [ControlSessionInfo] = []
    /// `DaemonStore.appliedSequence` of each remote session's store when
    /// this topology was built, by `ControlSessionInfo.id` (the home
    /// session's is `daemonSequence`).
    public var sessionSequences: [String: UInt64] = [:]

    public init() {}

    /// What `snapshot.get` reports as `loaded`: the live tree is applied and no launch step can still retire one of
    /// its panes, so an agent or the CLI may act on the ids it lists.
    public var isReady: Bool { isLoaded && !isProvisional && !isSettling }

    /// The session `id` names (a `ControlSessionInfo.id`); nil for the home session or an unknown id.
    public func session(id: String?) -> ControlSessionInfo? {
        guard let id else { return nil }
        return sessions.first { $0.id == id }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isLoaded == rhs.isLoaded
            && lhs.isProvisional == rhs.isProvisional
            && lhs.isSettling == rhs.isSettling
            && lhs.daemonState == rhs.daemonState
            && lhs.daemonFailure == rhs.daemonFailure
            && lhs.windows == rhs.windows
            && lhs.workspaceGroups == rhs.workspaceGroups
            && lhs.workspaces == rhs.workspaces
            && lhs.focus == rhs.focus
            && lhs.daemonSequence == rhs.daemonSequence
            && lhs.sessions == rhs.sessions
            && lhs.sessionSequences == rhs.sessionSequences
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(isLoaded)
        hasher.combine(isProvisional)
        hasher.combine(isSettling)
        hasher.combine(daemonState)
        hasher.combine(daemonFailure)
        hasher.combine(windows)
        hasher.combine(workspaceGroups)
        hasher.combine(workspaces)
        hasher.combine(focus)
        hasher.combine(daemonSequence)
        hasher.combine(sessions)
        hasher.combine(sessionSequences)
    }

    /// True when the topology has workspaces whose O(1) lookup index has not been built yet.
    var needsIndex: Bool { index == nil && !workspaces.isEmpty }

    /// Builds a value-type lookup index for the current `workspaces` (safe to compute off the main actor).
    func builtIndex() -> ControlTopologyIndex { ControlTopologyIndex(workspaces) }

    /// Installs a pre-built lookup index for the current `workspaces`.
    mutating func installIndex(_ built: ControlTopologyIndex) { index = built }

    /// Populates the O(1) lookup index in place if not already built.
    public mutating func ensureIndexed() {
        if needsIndex { index = ControlTopologyIndex(workspaces) }
    }

    /// Returns a copy with its O(1) lookup index populated.
    public func indexed() -> Self {
        var copy = self
        copy.ensureIndexed()
        return copy
    }

    private func screen(at ref: ControlTopologyIndex.ScreenRef) -> ControlScreenInfo? {
        workspaces[checked: ref.workspace]?.screens[checked: ref.screen]
    }

    private func pane(at ref: ControlTopologyIndex.PaneRef) -> (pane: ControlPaneInfo, workspace: ControlWorkspaceInfo)? {
        guard let ws = workspaces[checked: ref.workspace],
              let pane = ws.screens[checked: ref.screen]?.panes[checked: ref.pane] else { return nil }
        return (pane, ws)
    }

    private func tab(at ref: ControlTopologyIndex.TabRef) -> (tab: ControlTabInfo, pane: ControlPaneInfo, workspace: ControlWorkspaceInfo)? {
        guard let ws = workspaces[checked: ref.workspace],
              let pane = ws.screens[checked: ref.screen]?.panes[checked: ref.pane],
              let tab = pane.tabs[checked: ref.tab] else { return nil }
        return (tab, pane, ws)
    }

    public func workspace(id: String) -> ControlWorkspaceInfo? {
        if let index { return index.workspaceByKey[id].flatMap { workspaces[checked: $0] } }
        return workspaces.first { $0.id == id || $0.handle == id || ($0.resourceID != nil && $0.resourceID == id) }
    }

    /// The first workspace whose durable `id` equals `id`, in O(1) when indexed.
    public func workspace(exactID id: String) -> ControlWorkspaceInfo? {
        if let index { return index.workspaceByExactID[id].flatMap { workspaces[checked: $0] } }
        return workspaces.first { $0.id == id }
    }

    /// Every workspace whose durable `id` equals `id` (preserving topology order), in O(matches) when indexed.
    public func workspaces(exactID id: String) -> [ControlWorkspaceInfo] {
        if let index { return (index.workspaceIndicesByID[id] ?? []).compactMap { workspaces[checked: $0] } }
        return workspaces.filter { $0.id == id }
    }

    /// Whether any workspace with durable id `workspaceID` in `sessionID` holds pane `paneID`.
    public func workspace(_ workspaceID: String, inSession sessionID: String?, containsPane paneID: String) -> Bool {
        if let index {
            guard let wsIndices = index.workspaceIndicesByID[workspaceID],
                  let paneWorkspaces = index.paneWorkspaceIndicesByID[paneID] else { return false }
            return wsIndices.contains { wsIndex in
                workspaces[checked: wsIndex]?.sessionID == sessionID && paneWorkspaces.contains(wsIndex)
            }
        }
        return workspaces.contains {
            $0.id == workspaceID && $0.sessionID == sessionID && $0.panes.contains { $0.id == paneID }
        }
    }

    /// The first workspace holding a tab with durable `id == tabID`, in O(1) when indexed.
    public func workspace(holdingTabID tabID: String) -> ControlWorkspaceInfo? {
        if let index { return index.tabByID[tabID].flatMap { workspaces[checked: $0.workspace] } }
        return workspaces.first { $0.screens.contains { $0.panes.contains { $0.tabs.contains { $0.id == tabID } } } }
    }

    /// The first screen with daemon handle `handle`, in O(1) when indexed.
    public func screen(handle: String) -> ControlScreenInfo? {
        if let index { return index.screenByHandle[handle].flatMap(screen(at:)) }
        return workspaces.lazy.flatMap(\.screens).first { $0.handle == handle }
    }

    /// The first pane with daemon handle `handle`, in O(1) when indexed.
    public func pane(handle: String) -> ControlPaneInfo? {
        if let index { return index.paneByHandle[handle].flatMap(pane(at:))?.pane }
        return workspaces.lazy.flatMap(\.screens).flatMap(\.panes).first { $0.handle == handle }
    }

    /// The first tab with daemon surface handle `surface`, in O(1) when indexed.
    public func tab(surface: String) -> ControlTabInfo? {
        if let index { return index.tabBySurface[surface].flatMap(tab(at:))?.tab }
        return workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first { $0.surface == surface }
    }

    /// The first tab with daemon `terminalID`, in O(1) when indexed.
    public func tab(terminalID: String) -> ControlTabInfo? {
        if let index { return index.tabByTerminalID[terminalID].flatMap(tab(at:))?.tab }
        return workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first { $0.terminalID == terminalID }
    }

    /// The pane with durable id or handle `id`, and its workspace.
    public func pane(id: String) -> (pane: ControlPaneInfo, workspace: ControlWorkspaceInfo)? {
        if let index { return index.paneByKey[id].flatMap(pane(at:)) }
        for workspace in workspaces {
            for screen in workspace.screens {
                if let pane = screen.panes.first(where: { $0.id == id || $0.handle == id }) { return (pane, workspace) }
            }
        }
        return nil
    }

    /// The tab with durable id or surface handle `id`, its pane, and workspace.
    public func tab(id: String) -> (tab: ControlTabInfo, pane: ControlPaneInfo, workspace: ControlWorkspaceInfo)? {
        if let index { return index.tabByKey[id].flatMap(tab(at:)) }
        for workspace in workspaces {
            for screen in workspace.screens {
                for pane in screen.panes {
                    if let tab = pane.tabs.first(where: { $0.id == id || $0.surface == id }) { return (tab, pane, workspace) }
                }
            }
        }
        return nil
    }

    /// The id of the tab that shows `terminal` (a daemon terminal id or a public `term_…` id), or
    /// nil (another session's terminal): the caller's tab of `cmux open` and `browser.open_link`.
    public func tabID(ofTerminal terminal: String) -> String? {
        if let index { return index.tabByTerminal[terminal].flatMap(tab(at:))?.tab.id }
        for workspace in workspaces {
            for pane in workspace.panes {
                if let tab = pane.tabs.first(where: { $0.terminalID == terminal || $0.terminalResourceID == terminal }) { return tab.id }
            }
        }
        return nil
    }

    public var tabCount: Int { workspaces.reduce(0) { $0 + $1.screens.reduce(0) { $0 + $1.panes.reduce(0) { $0 + $1.tabs.count } } } }
}
