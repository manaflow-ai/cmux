#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileModel
import CmuxMobileSettings
import Foundation

/// `-cmux-mobile-demo offline-reason-*`: the mock account's Macs offline for the reason each one
/// said (PROTOCOL.md "Why a Mac is offline"), read through the phone's one rule
/// (``MacPresenceReading``), so every surface shows the words of ``MacOfflineCopy``:
/// - `offline-reason-<word>`: Workspaces, the team's one Mac ("Mac Studio") offline for `<word>`,
///   its kept rows under its own note (with `-cmux-mobile-mock-no-workspaces YES`: the page's
///   empty state);
/// - `offline-reason-home-<word>`: Home for that Mac, nothing kept (its empty state);
/// - `offline-reason-several`: two Macs, one quit and one asleep: "Your Macs are offline", each
///   Mac's line saying its own reason;
/// - `offline-reason-devices`: Settings → Devices, one Mac per reason and one that said nothing;
/// - `pull-one-mac-asleep`: Workspaces with two Macs, Mac Studio awake and MacBook Pro asleep with its
///   link still open (`asleep-online`), each with its kept rows, for a pull whose read of the asleep Mac
///   never answers (the pull rig's read, `CMUX_MOBILE_LIST_REFRESH_SECONDS`, stands in for it);
/// - `pull-one-mac-asleep-home`: Home for that asleep Mac, its kept rows over the link still open.
///
/// `<word>`: `quit`, `sleep`, `connections-off`, `signed-out`, or `asleep-online` (listed online
/// with `sleep`: its socket is half open while it sleeps). The Macs carry no person's name.
extension DemoDriver {
    nonisolated static let offlineReasonWords = ["quit", "sleep", "connections-off", "signed-out", "asleep-online"]

    nonisolated static let offlineReasonNames: Set<String> = Set(
        offlineReasonWords.flatMap { ["offline-reason-\($0)", "offline-reason-home-\($0)"] }
            + ["offline-reason-several", "offline-reason-devices", "pull-one-mac-asleep", "pull-one-mac-asleep-home"]
    )

    /// The Mac as the service would list it for a scene's word.
    nonisolated static func offlineReasonReading(_ word: String?) -> MacPresenceReading {
        switch word {
        case "asleep-online"?: MacPresenceReading(online: true, offlineReason: "sleep")
        case let word?: MacPresenceReading(online: false, offlineReason: word.replacingOccurrences(of: "-", with: "_"))
        case nil: MacPresenceReading(online: false, offlineReason: nil)
        }
    }

    func offlineReasons(_ name: String) async {
        let store = shell.store
        // The rows' clock, so each "Last seen 5m ago" reads exactly that.
        let now = MinuteClock.shared.now
        func mac(_ id: String, _ macName: String, _ word: String?, minutesAgo: Double) -> MacDevice {
            let reading = Self.offlineReasonReading(word)
            return MacDevice(id: id, name: macName, isOnline: reading.isOnline, lastSeenAt: now.addingTimeInterval(-minutesAgo * 60),
                             offlineReason: reading.offlineReason)
        }
        /// The active team's Macs; `othersEmpty`: the other teams list none (Devices lists every team's).
        func setMacs(_ macs: [MacDevice], othersEmpty: Bool = false) {
            store.teams = store.teams.map { team in
                var team = team
                if team.id == store.activeTeamID { team.macs = macs } else if othersEmpty { team.macs = [] }
                return team
            }
        }
        let awake = MacDevice(id: "mac-studio", name: "Mac Studio", isOnline: true, lastSeenAt: now)
        switch name {
        case "pull-one-mac-asleep":
            setMacs([awake, mac("mbp", "MacBook Pro", "asleep-online", minutesAgo: 2)])
            shell.tab = .workspaces
        case "pull-one-mac-asleep-home":
            MacHomeFeed.shared.seedStressRows(count: 6, macID: "mbp", pinned: 2)
            setMacs([awake, mac("mbp", "MacBook Pro", "asleep-online", minutesAgo: 2)])
            store.tracksMacData = true
            // A sleeping Mac's link can stay open with nothing answering on it.
            store.macConnection["mac-studio"] = .connected
            store.macConnection["mbp"] = .connected
            shell.tab = .home
        case "offline-reason-several":
            setMacs([mac("mac-studio", "Mac Studio", "quit", minutesAgo: 5), mac("mbp", "MacBook Pro", "sleep", minutesAgo: 120)])
            shell.tab = .workspaces
        case "offline-reason-devices":
            setMacs([
                mac("mac-studio", "Mac Studio", "quit", minutesAgo: 5),
                mac("mbp", "MacBook Pro", "sleep", minutesAgo: 120),
                mac("mac-mini", "Mac mini", "connections-off", minutesAgo: 30),
                mac("imac", "iMac", "signed-out", minutesAgo: 60 * 26),
                mac("mba", "MacBook Air", nil, minutesAgo: 60 * 3),
            ], othersEmpty: true)
            shell.tab = .settings
            await pause(0.6)
            shell.settingsPath = [.devices]
        case _ where name.hasPrefix("offline-reason-home-"):
            let word = String(name.dropFirst("offline-reason-home-".count))
            // Nothing kept: Home's empty state for its Mac, in the words Workspaces uses.
            MacHomeFeed.shared.seedStressRows(count: 0, macID: "mac-studio")
            setMacs([mac("mac-studio", "Mac Studio", word, minutesAgo: 5), mac("mbp", "MacBook Pro", nil, minutesAgo: 120)])
            store.tracksMacData = true
            // An offline Mac is never dialed, so it has no link state, as in the live app; Home reads
            // that as offline and says the Mac's own reason.
            store.macConnection["mac-studio"] = nil
            shell.tab = .home
        default:
            let word = String(name.dropFirst("offline-reason-".count))
            setMacs([mac("mac-studio", "Mac Studio", word, minutesAgo: 5)])
            shell.tab = .workspaces
        }
    }
}
#endif
