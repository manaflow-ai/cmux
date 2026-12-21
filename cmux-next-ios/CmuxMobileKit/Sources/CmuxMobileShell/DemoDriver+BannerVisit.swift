#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo banner-*`: the connection banner over Workspaces comes soon after launch and goes
/// again. The list must give the banner's room back each time (WorkspacesTopGapUITests):
/// - `banner-visit`: "Offline", for `CMUX_MOBILE_DEMO_BANNER_SECONDS` (default 6), then none;
/// - `banner-launch`: a launch that dials a Mac, as Aziz's iPhone's timeline had it (2026-12-21): the last
///   known rows under a banner, then "Updating…" for 1.1 s as the rows turn live, then none;
/// - `banner-pull`: "Offline" until the list rig's pull to refresh (`CMUX_MOBILE_LIST_REFRESH_SECONDS`)
///   answers. The answer of a read already out takes "Updating…" away and closes the pull's slot at once.
extension DemoDriver {
    nonisolated static let bannerVisitNames: Set<String> = ["banner-visit", "banner-launch", "banner-pull"]

    /// Called as the list rig's pull to refresh answers.
    static var rigRefreshed: (@MainActor () -> Void)?

    func bannerVisit(_ name: String) async {
        let store = shell.store
        shell.tab = .workspaces
        let macIDs = store.teams.flatMap(\.macs).filter(\.isOnline).map(\.id)
        if name == "banner-launch" {
            for id in macIDs {
                var machine = MacDataMachine()
                machine.handle(.restored(count: store.workspaces.filter { $0.macID == id }.count, savedAt: Date()))
                machine.handle(.connecting)
                store.macData[id] = machine
                store.setMacListReading(true, macID: id)
            }
            store.tracksMacData = true
        }
        store.isOffline = true
        if name == "banner-pull" {
            Self.rigRefreshed = { store.isOffline = false }
            return
        }
        let seconds = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_BANNER_SECONDS"].flatMap(Double.init) ?? 6
        try? await Task.sleep(for: .seconds(seconds))
        guard name == "banner-launch" else {
            store.isOffline = false
            return
        }
        for id in macIDs {
            store.macData[id]?.handle(.received(count: store.workspaces.filter { $0.macID == id }.count))
            store.setMacListPartial(true, macID: id)
        }
        try? await Task.sleep(for: .seconds(0.5))
        store.isOffline = false
        try? await Task.sleep(for: .seconds(1.1))
        for id in macIDs {
            store.setMacListPartial(false, macID: id)
            store.setMacListReading(false, macID: id)
        }
    }
}
#endif
