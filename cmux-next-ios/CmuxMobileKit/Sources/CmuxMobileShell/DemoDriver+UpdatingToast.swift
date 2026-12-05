#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo updating-*`: a list whose rows show while it reads again, which says
/// "Updating…" in the screen's top toast, never in a chip over the tab bar or the page's subtitle
/// (UpdatingToastUITests; Aziz, 2026-12-05: "the updating chip below is redundant ui. we already have
/// a toast in the app that's also used in chief and says "Reconnecting", so we should use that same
/// toast as well when updating is happening"):
/// - `updating-home`: Home with eight rows, its Mac linked; at the update's start they become rows
///   kept from an earlier read while the Mac's list is on its way;
/// - `updating-workspaces`: Workspaces; at the update's start every online Mac's rows become its
///   last-known rows while its link connects.
///
/// The update starts at `CMUX_MOBILE_DEMO_UPDATE_AT` (seconds since 1970, the wall clock the simulator
/// shares with the UI test runner, so the test times the toast from it), else as soon as the page
/// shows. The list answers `CMUX_MOBILE_DEMO_UPDATE_SECONDS` after the start (default 30: past the
/// toast's 10 s bound, so the toast shows, then goes); a value under 10 is a quick refresh, which
/// shows nothing. `-cmux-mobile-banner-demo reconnecting` puts the shell's "Reconnecting…" over
/// Workspaces at the same time (the one toast it shows). Only what the tree before the move had, so
/// the same test shows the chip there.
extension DemoDriver {
    nonisolated static let updatingToastNames: Set<String> = ["updating-home", "updating-workspaces"]

    /// How long the list takes to answer, from the update's start.
    nonisolated static var updateSeconds: Double {
        ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_UPDATE_SECONDS"].flatMap(Double.init) ?? 30
    }

    /// When the update starts (`CMUX_MOBILE_DEMO_UPDATE_AT`); nil: as soon as the page shows.
    nonisolated static var updateAt: Date? {
        ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_UPDATE_AT"].flatMap(Double.init)
            .map { Date(timeIntervalSince1970: $0) }
    }

    /// Waits until `at` (demo pacing on the shared wall clock, not synchronization), with a tight
    /// tolerance: a sleep's default leeway would skew what the test times.
    private func wait(until at: Date) async {
        let wait = at.timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(for: .seconds(wait), tolerance: .milliseconds(10)) }
    }

    func updatingToast(_ name: String) async {
        switch name {
        case "updating-home":
            MacHomeFeed.shared.seedStressRows(count: 8, macID: "mac-studio")
            shell.store.tracksMacData = true
            shell.store.macConnection["mac-studio"] = .connected
            shell.tab = .home
            let start = Self.updateAt ?? Date()
            await wait(until: start)
            MacHomeFeed.shared.seedKeptRowsForDemo(count: 8, macID: "mac-studio")
            await wait(until: start.addingTimeInterval(Self.updateSeconds))
            MacHomeFeed.shared.answerKeptRowsForDemo()
        default:
            let store = shell.store
            shell.tab = .workspaces
            let start = Self.updateAt ?? Date()
            await wait(until: start)
            let macIDs = store.teams.flatMap(\.macs).filter(\.isOnline).map(\.id)
            for id in macIDs {
                var machine = MacDataMachine()
                machine.handle(.restored(count: store.workspaces.filter { $0.macID == id }.count, savedAt: Date()))
                machine.handle(.connecting)
                store.macData[id] = machine
            }
            store.tracksMacData = true
            await wait(until: start.addingTimeInterval(Self.updateSeconds))
            for id in macIDs {
                store.macData[id]?.handle(.received(count: store.workspaces.filter { $0.macID == id }.count))
            }
        }
    }
}
#endif
