// DEBUG and Demo builds only: mock mode's Mac that cmux is not open on, for Start cmux's checks.
#if DEBUG
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-mock-mac-standby MODE` (with `-cmux-mobile-mock-macs-offline YES`): the team's Macs are offline,
/// and the Mac Studio's standby helper is connected (PROTOCOL.md "Starting cmux from a phone"), so Workspaces
/// offers Start cmux. A tap goes as a live start does (``MacStarts``): `starts` brings the Mac online after four
/// seconds (as long as a real Mac takes to open cmux, so a UI test sees "Starting"); `refuses` says it did not
/// start (the Mac refused this phone); `busy` is refused for too many starts, which offers Start cmux again;
/// `never` stays "Starting" (the patience is the live one). StartMacFromPhoneUITests.
@MainActor
enum MockMacStandby {
    static let macID = "mac-studio"

    static func runIfConfigured(store: AppStore) {
        guard let mode = UserDefaults.standard.string(forKey: "cmux-mobile-mock-mac-standby") else { return }
        store.macStarts.listed(macID, standby: true, online: false)
        store.startMac = { [weak store] macID in
            guard let store else { return }
            let start = store.macStarts.begin(macID)
            // task-owner: one mock start per tap; the store outlives it in mock mode
            Task { @MainActor [weak store] in
                try? await Task.sleep(for: mode == "starts" ? .seconds(4) : .milliseconds(1500))
                guard let store else { return }
                switch mode {
                case "refuses":
                    store.macStarts.answered(macID, start: start, failure: .refused("not_paired"))
                case "busy":
                    store.macStarts.answered(macID, start: start, failure: .refused("rate_limited"))
                case "starts":
                    store.macStarts.answered(macID, start: start, failure: nil)
                    store.macStarts.listed(macID, standby: true, online: true)
                    for team in store.teams {
                        store.setMacs(team.macs.map { mac in
                            var mac = mac
                            if mac.id == macID { mac.isOnline = true }
                            return mac
                        }, teamID: team.id)
                    }
                default:
                    store.macStarts.answered(macID, start: start, failure: nil)
                }
            }
        }
    }
}
#endif
