// DEBUG and Demo builds only: mock mode's Mac with agents at work, for the New Workspace menu's checks.
#if DEBUG
import CmuxMobileModel
import Foundation

/// `CMUX_MOBILE_MOCK_AGENTS_TICK=1`: a Mac whose agents keep working, as Aziz's do. Every 0.3 s one of
/// two rows in different folders ("cmux.com" in ~/Development/web, "ghostty" in ~/Development/ghostty)
/// gets new activity through the live path (`AppStore.updateWorkspaces`), the way a Mac's publish
/// does, so the order of the Mac's recent folders keeps changing (`OpenRecentMenuStableTests`,
/// `WorkspaceMenuOpenRecentUITests`).
@MainActor
enum MockAgentsWorkingTicker {
    static func runIfConfigured(store: AppStore) {
        guard ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_AGENTS_TICK"] == "1" else { return }
        Task { @MainActor [weak store] in
            var tick = 0
            while let store {
                try? await Task.sleep(for: .milliseconds(300))
                tick += 1
                guard var row = store.workspace(id: tick % 2 == 0 ? "ws-web" : "ws-ghostty") else { continue }
                row.lastActivityAt = Date()
                store.updateWorkspaces(macID: row.macID, rows: [row])
            }
        }
    }
}
#endif
