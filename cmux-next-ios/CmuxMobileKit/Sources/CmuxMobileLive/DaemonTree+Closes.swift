import CmuxMobileModel
import Foundation

/// What the Mac closed, in the phone's ids, for the closed-under-you ledger (`AppStore.noteClosed`):
/// a `tab-closed`, `pane-closed`, `screen-closed` or `workspace-closed` read against the tree the
/// phone holds just before it (the tree after it no longer has what closed).
public struct DaemonCloses: Equatable, Sendable {
    /// Each closed tab's id, to its workspace's.
    public var tabs: [String: String] = [:]
    public var workspaces: Set<String> = []

    public var isEmpty: Bool { tabs.isEmpty && workspaces.isEmpty }

    public init(tabs: [String: String] = [:], workspaces: Set<String> = []) {
        self.tabs = tabs
        self.workspaces = workspaces
    }
}

extension DaemonTree {
    /// What `delta` closes, read in this tree (the one before it). Empty for any other kind, or
    /// when this tree does not hold what it names (a replayed close, a tree not listed yet).
    public func closes(of delta: DaemonTreeDelta) -> DaemonCloses {
        guard delta.kind.isClose else { return DaemonCloses() }
        let surfaceTab = delta.surface.map { Self.tabID(surface: $0) }
        let found = workspace(handle: delta.workspace, key: delta.workspaceKey)
            ?? surfaceTab.flatMap { tab in (workspaces + homeWorkspaces).first { $0.tabStubs.contains { $0.id == tab } } }
        guard let owner = found else { return DaemonCloses() }
        var closes = DaemonCloses()
        let tabs: [String]
        switch delta.kind {
        case .workspaceClosed:
            closes.workspaces.insert(owner.id)
            tabs = owner.tabStubs.map(\.id)
        case .tabClosed:
            // Only a tab this tree lists: a replayed close says nothing twice.
            tabs = surfaceTab.map { tab in owner.tabStubs.contains { $0.id == tab } ? [tab] : [] } ?? []
        case .paneClosed:
            guard let pane = delta.pane else { return closes }
            tabs = owner.tabStubs.map(\.id).filter { tabPlaces[$0]?.pane == pane }
        case .screenClosed:
            guard let screen = delta.screen else { return closes }
            tabs = owner.layout?.screens.first { $0.id == screen }?.panes.flatMap(\.tabIDs) ?? []
        default:
            tabs = []
        }
        for tab in tabs { closes.tabs[tab] = owner.id }
        return closes
    }

    /// What closed when programs ended with no close event (a terminal the Mac hosts closes on
    /// exit: its `surface-exited`, then a list without its tab): each tab of `exited` this tree
    /// lists and `after` does not, and its workspace when `after` no longer lists that (its last
    /// tab took it). A tab `after` lists anywhere moved; it did not close.
    public func exitCloses(to after: DaemonTree, exited: Set<Int>) -> DaemonCloses {
        var closes = DaemonCloses()
        for surface in exited {
            let tab = Self.tabID(surface: surface)
            guard surfaces[tab] != nil, after.surfaces[tab] == nil else { continue }
            let holds: (Workspace) -> Bool = { $0.tabStubs.contains { $0.id == tab } }
            guard let owner = workspaces.first(where: holds) ?? homeWorkspaces.first(where: holds) else { continue }
            closes.tabs[tab] = owner.id
            let kept = after.workspaces.contains { $0.id == owner.id } || after.homeWorkspaces.contains { $0.id == owner.id }
            if !owner.isHome, !kept { closes.workspaces.insert(owner.id) }
        }
        return closes
    }

    /// The workspace a delta names: by its key when it has one, else by the daemon's number.
    private func workspace(handle: Int?, key: String?) -> Workspace? {
        let all = workspaces + homeWorkspaces
        if let key, let found = all.first(where: { $0.id == key }) { return found }
        guard let handle, let key = workspaceNumbers.first(where: { $0.value == handle })?.key else { return nil }
        return all.first { $0.id == key }
    }
}

extension DaemonEvent {
    /// A `surface-exited` line: its surface, and how its program ended (`end.kind`).
    public struct SurfaceEnd: Equatable, Sendable {
        public var surface: Int
        /// The daemon's `end.kind`: `exited` (the program ended by itself, with its code),
        /// `signaled` (killed, as a close kills it), `host_lost`; nil when the line has no end.
        public var kind: String?

        public init(surface: Int, kind: String? = nil) {
            self.surface = surface
            self.kind = kind
        }

        /// The program ended by itself: with close on exit, that is why its tab closed.
        public var endedByItself: Bool { kind == "exited" }
        /// The Mac lost the terminal's host: its tabs stay.
        public var hostLost: Bool { kind == "host_lost" }
    }

    /// The surface a `surface-exited` line names (its program ended; with close on exit, its tab
    /// closes next). The event itself re-lists the tree (`parse`); this reads only its surface.
    public static func exitedSurface(_ line: Data) -> Int? { surfaceEnd(line)?.surface }

    /// A `surface-exited` line's surface and end.
    public static func surfaceEnd(_ line: Data) -> SurfaceEnd? {
        guard line.range(of: Data("surface-exited".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["event"] as? String == "surface-exited", let surface = object["surface"] as? Int else { return nil }
        return SurfaceEnd(surface: surface, kind: (object["end"] as? [String: Any])?["kind"] as? String)
    }
}
