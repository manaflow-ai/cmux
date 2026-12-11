#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo updating-*`: a list whose rows show while it reads again, which says
/// "Updating…" in the screen's top toast, never in a chip over the tab bar or the page's subtitle
/// (UpdatingToastUITests; Aziz, 2026-12-05: "the updating chip below is redundant ui. we already have
/// a toast in the app that's also used in chief and says "Reconnecting", so we should use that same
/// toast as well when updating is happening"):
/// - `updating-workspaces`: Workspaces; at the update's start every online Mac's rows become its
///   last-known rows while its link connects.
/// - `updating-workspaces-unlinked`: the same, and no Mac can take a new workspace until the list
///   answers (its link is connecting, as live): the list dimmed with New Workspace's + dimmed over
///   its rows, with eight more rows so one sits under the + (WorkspaceComposeDimmedTapUITests).
///
/// The update starts at `CMUX_MOBILE_DEMO_UPDATE_AT` (seconds since 1970, the wall clock the simulator
/// shares with the UI test runner, so the test times the toast from it), else as soon as the page
/// shows. The list answers `CMUX_MOBILE_DEMO_UPDATE_SECONDS` after the start (default 30: past the
/// toast's 10 s bound, so the toast shows, then goes); a value under 10 is a quick refresh, which
/// shows nothing. `-cmux-mobile-banner-demo reconnecting` puts the shell's "Reconnecting…" over
/// Workspaces at the same time (the one toast it shows). Only what the tree before the move had, so
/// the same test shows the chip there.
extension DemoDriver {
    nonisolated static let updatingToastNames: Set<String> = ["updating-workspaces", "updating-workspaces-unlinked"]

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
        let store = shell.store
        shell.tab = .workspaces
        let start = Self.updateAt ?? Date()
        let macIDs = store.teams.flatMap(\.macs).filter(\.isOnline).map(\.id)
        let unlinked = name == "updating-workspaces-unlinked"
        if unlinked, let mac = macIDs.first {
            // Enough rows that one sits under the + at the bottom right, as on a phone with a long list.
            let oldest = store.workspaces.map(\.lastActivityAt).min() ?? Date()
            let more = (1...8).map { n in
                Workspace(id: "ws-more-\(n)", macID: mac, title: "project \(n)", directory: "~/Development/project-\(n)",
                          branch: "main", tabs: [WorkspaceTab(id: "t-more-\(n)", kind: .terminal, title: "zsh", subtitle: "~")],
                          lastActivityAt: oldest.addingTimeInterval(Double(-3600 * n)))
            }
            store.workspaces += more
        }
        await wait(until: start)
        for id in macIDs {
            var machine = MacDataMachine()
            machine.handle(.restored(count: store.workspaces.filter { $0.macID == id }.count, savedAt: Date()))
            machine.handle(.connecting)
            store.macData[id] = machine
        }
        if unlinked {
            for id in macIDs { store.macConnection[id] = .connecting }
            shell.mockCreation.linkDown = Set(macIDs)
        }
        store.tracksMacData = true
        await wait(until: start.addingTimeInterval(Self.updateSeconds))
        for id in macIDs {
            store.macData[id]?.handle(.received(count: store.workspaces.filter { $0.macID == id }.count))
        }
        if unlinked {
            for id in macIDs { store.macConnection[id] = .connected }
            shell.mockCreation.linkDown = []
        }
    }
}
#endif
