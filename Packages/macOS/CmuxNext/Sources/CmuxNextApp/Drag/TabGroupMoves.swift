import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextWorkspaceNaming
import Foundation

/// Whole-group drag commits (`tab-groups-v1`): one daemon command each,
/// sent to the daemon that owns the group (`GroupOwnership`); a target on
/// another machine is refused (workspaces never mix machines). Groups exist
/// only on daemons that support them, so there is no fallback.
enum TabGroupMoves {
    typealias Completion = @MainActor (Bool) -> Void

    static func move(_ group: TabGroupID, to pane: PaneModel, index: Int, services: AppServices,
                     transaction: ClientTransactionID, completion: @escaping Completion) {
        guard let daemon = owner(of: group, target: pane, services: services),
              !refusesIncognitoCrossing(group, to: pane, services: services),
              !ChatDockRules.refusesGroupMove(to: pane, services: services) else { return completion(false) }
        let target = pane.handle
        run("move-tab-group", daemon: daemon, completion: depart(group, into: pane, services: services, then: completion)) { connection in
            _ = try await connection.moveTabGroup(group, to: target, index: index, transaction: transaction)
        }
    }

    /// `roomDecided`: see `TabMoves.toNewSplit`.
    /// `emptying`: the pane the move closes (the group was all of it), left out of `layout.splitSizing`.
    static func toNewSplit(_ group: TabGroupID, pane: PaneModel, edge: PaneEdge, services: AppServices, roomDecided: Bool = false,
                           emptying: PaneModel? = nil, transaction: ClientTransactionID, completion: @escaping Completion) {
        guard let daemon = owner(of: group, target: pane, services: services),
              !refusesIncognitoCrossing(group, to: pane, services: services) else { return completion(false) }
        let decision = ChatDockRules.dropSplit(roomDecided: roomDecided, intoChatDock: ChatDockRules.isChatDock(pane, services: services)) {
            services.splitRoom(for: pane, edge: edge)
        }
        switch decision {
        case .split:
            break
        case .newColumn(let afterColumn, _):
            return toNewColumn(group, anchor: pane, afterColumn: afterColumn, services: services, transaction: transaction, completion: completion)
        case .refused(let reason):
            services.registry.refuse(reason)
            return completion(false)
        }
        let target = pane.handle, atomicPolicy = LayoutSizingCoordinator.splitPolicy(daemon: daemon, layoutModel: services.paneController(for: pane)?.workspace?.layoutModel)
        let sizing: @MainActor () -> Void = atomicPolicy == nil ? services.splitSizing(for: pane, edge: edge, emptying: emptying) : {}
        let completion = depart(group, services: services, then: completion)
        run("move-tab-group-to-split", daemon: daemon, completion: { ok in if ok, atomicPolicy == nil { sizing() }; completion(ok) }) { connection in
            _ = try await connection.moveTabGroupToSplit(group, pane: target, edge: edge, sizing: atomicPolicy, transaction: transaction)
        }
    }

    static func toNewColumn(_ group: TabGroupID, anchor pane: PaneModel, afterColumn: DaemonColumnID?, services: AppServices,
                            transaction: ClientTransactionID, completion: @escaping Completion) {
        guard let daemon = owner(of: group, target: pane, services: services),
              !refusesIncognitoCrossing(group, to: pane, services: services) else { return completion(false) }
        let target = pane.handle
        let width = services.newColumnWidth(nextTo: pane)
        run("move-tab-group-to-column", daemon: daemon, completion: depart(group, services: services, then: completion)) { connection in
            _ = try await connection.moveTabGroupToColumn(group, target: .pane(target), afterColumn: afterColumn, width: width,
                                                          transaction: transaction)
        }
    }

    /// Returns the new workspace key, or nil on failure.
    static func toNewWorkspace(_ group: TabGroupID, workspaceGroup: WorkspaceGroupID?, index: Int?, services: AppServices,
                               transaction: ClientTransactionID) async -> WorkspaceKey? {
        guard let daemon = GroupOwnership.daemon(holdingTabGroup: group, machines: services.machines) else { return nil }
        let before = Set(daemon.store.workspaces.compactMap(\.key))
        let name = newWorkspaceName(for: group, store: daemon.store, services: services)
        let departed = depart(group, services: services) { _ in }
        let key = await daemon.request("move-tab-group-to-new-workspace") { connection -> WorkspaceKey? in
            let result = try await connection.moveTabGroupToNewWorkspace(group, workspaceGroup: workspaceGroup, index: index,
                                                                         transaction: transaction)
            let created = if let key = result.key { key } else {
                try await connection.listWorkspaces().workspaces.compactMap(\.key).first { !before.contains($0) }
            }
            // The workspace takes the group's name, else its first tab's (R15).
            // A failed rename keeps the default name; the move stands.
            if let created, let name { _ = try? await connection.renameWorkspace(created, to: name) }
            return created
        }
        departed(key ?? nil != nil)
        return key ?? nil
    }

    /// The group's tabs leave their panes by this move into `target` (nil: one it makes), not a close (`TabMoves.depart`; none
    /// stays in it): their strips drop them and the group's chip with no close. Returns `completion` behind the outcome.
    @MainActor static func depart(_ group: TabGroupID, into target: PaneModel? = nil, services: AppServices, then completion: @escaping Completion) -> Completion {
        guard let store = GroupOwnership.daemon(holdingTabGroup: group, machines: services.machines)?.store else { return completion }
        return tabs(of: group, in: store).reduce(completion) { next, tab in TabMoves.depart(tab, into: target, services: services)(false, next) }
    }

    private static func tabs(of group: TabGroupID, in store: DaemonStore) -> [TabModel] {
        (store.tabGroup(group)?.members ?? []).compactMap { member in
            switch member {
            case .surface(let surface): store.tab(surface: surface)
            case .tab(let resource): store.tab(id: resource.rawValue)
            }
        }
    }

    private static func newWorkspaceName(for group: TabGroupID, store: DaemonStore, services: AppServices) -> String? {
        let first = tabs(of: group, in: store).first
        return NewWorkspaceName.forGroup(name: store.tabGroup(group)?.name, firstTab: first.map { TabMoves.nameInput($0, services: services) })
    }

    /// True (and refused with a message) when `group` would move between an
    /// incognito window and a normal one.
    static func refusesIncognitoCrossing(_ group: TabGroupID, to pane: PaneModel, services: AppServices) -> Bool {
        guard services.windows.crossesIncognito(from: services.workspaceID(ofTabGroup: group), to: services.workspaceID(of: pane)) else {
            return false
        }
        services.registry.refuse(RefusalStrings.incognitoMismatch)
        return true
    }

    /// The daemon that owns `group`, when `pane` is on that machine too.
    static func owner(of group: TabGroupID, target pane: PaneModel, services: AppServices) -> DaemonService? {
        GroupOwnership.owner(ofTabGroup: group, sameMachineAs: services.daemon(for: pane), machines: services.machines)
    }

    private static func run(_ label: String, daemon: DaemonService,
                            completion: @escaping Completion, _ body: @escaping DaemonCommandBody) {
        Task {
            let ok = await daemon.request(label, body) != nil
            completion(ok)
        }
    }
}
