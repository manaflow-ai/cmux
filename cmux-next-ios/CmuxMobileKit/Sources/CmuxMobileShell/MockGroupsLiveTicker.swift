// DEBUG and Demo builds only: mock mode's live Mac for the workspace group checks.
#if DEBUG
import CmuxMobileModel
import Foundation

/// `CMUX_MOBILE_MOCK_GROUPS_TICK=1` (with `CMUX_MOBILE_MOCK_GROUPS=1`): a Mac that keeps sending
/// its rows, as a live Mac's tree does. Every second the loose "release 0.64" row and the grouped
/// "cmux.com" row get a new title through the live path (`AppStore.updateWorkspaces`), each with
/// the group as the Mac holds it: a fold made on the phone must survive every one of them
/// (GroupCollapseUITests). With `CMUX_MOBILE_MOCK_GROUPS_MAC_FOLDS=1` the Mac also folds and opens
/// Ship in its own sidebar every second: the phone's fold is its own and must not follow.
@MainActor
enum MockGroupsLiveTicker {
    static func runIfConfigured(store: AppStore) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CMUX_MOBILE_MOCK_GROUPS"] == "1", environment["CMUX_MOBILE_MOCK_GROUPS_TICK"] == "1" else { return }
        let macFolds = environment["CMUX_MOBILE_MOCK_GROUPS_MAC_FOLDS"] == "1"
        Task { @MainActor [weak store] in
            var tick = 0
            while let store {
                try? await Task.sleep(for: .seconds(1))
                tick += 1
                var rows: [Workspace] = []
                for (id, title) in [("ws-release", "release 0.64"), ("ws-web", "cmux.com")] {
                    guard var row = store.workspace(id: id) else { continue }
                    row.title = "\(title) · \(tick)"
                    if macFolds, row.group != nil { row.group?.isCollapsed = tick % 2 == 1 }
                    rows.append(row)
                }
                store.updateWorkspaces(macID: "mac-studio", rows: rows)
            }
        }
    }
}
#endif
