import CmuxMobileModel
import Foundation
import os

/// PROBE (scratch, not for merge): each list's menu ask and every row opened, logged; with `CMUX_PROBE_REMOVE_HELD=1`
/// the held row's workspace is removed 0.25 s after the ask, as a live update from its Mac would.
@MainActor enum ProbeHoldRemove {
    static let log = Logger(subsystem: "dev.cmux.mobile", category: "metal-hold")
    static weak var store: AppStore?

    static func asked(_ id: String, list: String) {
        log.notice("MENU-ASK list=\(list, privacy: .public) id=\(id, privacy: .public)")
        guard ProcessInfo.processInfo.environment["CMUX_PROBE_REMOVE_HELD"] == "1", id.hasPrefix("ws.") else { return }
        let workspaceID = String(id.dropFirst(3))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard let store, let held = store.workspace(id: workspaceID) else {
                log.notice("PROBE-REMOVED none id=\(workspaceID, privacy: .public)")
                return
            }
            let next = store.workspaces.filter { $0.macID == held.macID && $0.id != workspaceID }
                .sorted { ($0.sidebarIndex ?? 0) < ($1.sidebarIndex ?? 0) }
            store.replaceWorkspaces(macID: held.macID, with: next)
            log.notice("PROBE-REMOVED id=\(workspaceID, privacy: .public) gone=\(store.workspace(id: workspaceID) == nil, privacy: .public)")
        }
    }

    static func opened(_ id: String) { log.notice("ROW-OPEN id=\(id, privacy: .public)") }
}
