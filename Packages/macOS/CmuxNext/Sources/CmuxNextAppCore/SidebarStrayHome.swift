import CmuxNextDaemon
import CmuxNextDaemonService
public import CmuxNextSidebar
public import Foundation

/// Once per Mac, on launch: takes out of the sidebar layout any item that names a home workspace (`kind` "home", or
/// a window's own Home). Removing the Chief from the sidebar used to list its home workspace as an unremovable "home"
/// row (Leo 2026-12-10: "choosing "remove from sidebar" for chief makes it turn into an unremovable "home"
/// workspace"); a pin or a move into a section stored that row in the layout, where it stays after the row itself is
/// gone (`SidebarMapping` never lists a home workspace now). The ops are the Rust planner's
/// (`stray_home_item_ops`); they go out as one band edit, not an undo step.
@MainActor
public struct SidebarStrayHome {
    public init() {}
    public static let doneKey = "cmux.next.sidebar.strayHomeCleaned"

    /// Cleans `document` once `machines` list a home workspace; a no-op after it ran on this Mac. `active`: the
    /// sidebar document takes band edits. A failed send stays undone, so the next call (or launch) tries again.
    public static func cleanIfReady(_ document: SidebarLayoutDocument, active: Bool, machines: any WorkspaceRefMachines,
                                    defaults: UserDefaults = .standard, send: ([SidebarLayoutOp]) throws -> Void) {
        guard active, !machines.local.store.isProvisional, !defaults.bool(forKey: doneKey) else { return }
        var daemons = [machines.local]
        machines.forEachRemoteDaemon { daemons.append($0) }
        let refs = WorkspaceLayoutRefs(machines: machines)
        let homes = daemons.flatMap { daemon in daemon.store.workspaces.filter(\.isAnyHome).map { (daemon, $0) } }
        guard !homes.isEmpty else { return }
        let ops = document.strayHomeItemOps(homeRefs: homes.compactMap { refs.ref(for: $1, on: $0) })
        do {
            if !ops.isEmpty { try send(ops) }
            defaults.set(true, forKey: doneKey)
        } catch {}
    }
}
