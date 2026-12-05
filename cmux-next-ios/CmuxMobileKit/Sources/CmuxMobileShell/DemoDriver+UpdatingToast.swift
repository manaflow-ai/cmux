#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo updating-*`: a list whose rows show while it reads again, which says
/// "Updating…" in the screen's top toast, never in a chip over the tab bar or the page's subtitle
/// (UpdatingToastUITests; Aziz, 2026-12-05: "the updating chip below is redundant ui. we already have
/// a toast in the app that's also used in chief and says "Reconnecting", so we should use that same
/// toast as well when updating is happening"):
/// - `updating-home`: Home with eight rows kept from an earlier read, its Mac linked, its list on
///   the way;
/// - `updating-workspaces`: Workspaces with every Mac's last-known rows while its link connects.
///
/// The list answers `CMUX_MOBILE_DEMO_UPDATE_SECONDS` after the page shows (default 30: past the
/// toast's 10 s bound, so the toast shows, then goes); a value under 10 is a quick refresh, which
/// shows nothing. `-cmux-mobile-banner-demo reconnecting` puts the shell's "Reconnecting…" over
/// Workspaces at the same time (the one toast it shows). Only what the tree before the move had, so
/// the same test shows the chip there.
extension DemoDriver {
    nonisolated static let updatingToastNames: Set<String> = ["updating-home", "updating-workspaces"]

    /// When the list answers, after the page shows.
    nonisolated static var updateSeconds: Double {
        ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_UPDATE_SECONDS"].flatMap(Double.init) ?? 30
    }

    func updatingToast(_ name: String) async {
        switch name {
        case "updating-home":
            MacHomeFeed.shared.seedKeptRowsForDemo(count: 8, macID: "mac-studio")
            shell.store.tracksMacData = true
            shell.store.macConnection["mac-studio"] = .connected
            shell.tab = .home
            // Demo pacing (how long the Mac takes to answer), not synchronization.
            try? await Task.sleep(for: .seconds(Self.updateSeconds))
            MacHomeFeed.shared.answerKeptRowsForDemo()
        default:
            let store = shell.store
            shell.tab = .workspaces
            let macIDs = store.teams.flatMap(\.macs).filter(\.isOnline).map(\.id)
            for id in macIDs {
                var machine = MacDataMachine()
                machine.handle(.restored(count: store.workspaces.filter { $0.macID == id }.count, savedAt: Date()))
                machine.handle(.connecting)
                store.macData[id] = machine
            }
            store.tracksMacData = true
            // Demo pacing (how long the Macs take to answer), not synchronization.
            try? await Task.sleep(for: .seconds(Self.updateSeconds))
            for id in macIDs {
                store.macData[id]?.handle(.received(count: store.workspaces.filter { $0.macID == id }.count))
            }
        }
    }
}
#endif
