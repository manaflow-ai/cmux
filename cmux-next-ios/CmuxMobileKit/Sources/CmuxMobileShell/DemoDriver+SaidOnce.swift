#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo retry-said-once-*`: the states the redundant-UI audit's lane I40 changed, each
/// from one launch argument on the mock data (`retry-` names: Macs and team anonymized), for
/// `SaidOnceCaptureUITests`' before and after frames:
/// - `retry-said-once-list`: the Workspaces list (Needs You, working rows, the tab badge, the subtitle),
///   with a waiting row on the offline Mac too.
/// - `retry-said-once-asleep-empty`: every Mac offline and no row: the empty state.
/// - `retry-said-once-asleep-rows`: every Mac offline with their rows folded under their lines (one waiting).
/// - `retry-said-once-teammate`: a teammate's Mac in the team, never dialed from this phone.
/// - `retry-said-once-home-kept`: Home showing the rows this phone kept while the Mac's list comes.
/// - `retry-said-once-clip`: What's New's clip (`release-notes/next/clips/2026-12-04-iphone-workspaces-say-it-once.json`):
///   the list, then the offline Mac's row starts waiting (the badge stays), then an online Mac's
///   (it rises into Needs You and the badge counts it; the title stays plain).
extension DemoDriver {
    nonisolated static let saidOnceNames: Set<String> = [
        "retry-said-once-list", "retry-said-once-asleep-empty", "retry-said-once-asleep-rows",
        "retry-said-once-teammate", "retry-said-once-home-kept", "retry-said-once-clip",
    ]

    /// The teammate's Mac `retry-said-once-teammate` adds.
    static let saidOnceTeammateMacID = "teammate-mac"

    func saidOnce(_ name: String) async {
        let store = shell.store
        // The offline MacBook Pro's "zed" waits on the person too: Needs You never lists an
        // offline Mac's row, so neither may the tab badge.
        if name == "retry-said-once-list" || name == "retry-said-once-asleep-rows",
           let index = store.workspaces.firstIndex(where: { $0.id == "ws-zed" }) {
            store.workspaces[index].needsAttention = true
        }
        switch name {
        case "retry-said-once-list":
            shell.tab = .workspaces
        case "retry-said-once-asleep-empty", "retry-said-once-asleep-rows":
            store.teams = store.teams.map { team in
                guard team.id == store.activeTeamID else { return team }
                var team = team
                team.macs = team.macs.map { mac in
                    var mac = mac
                    mac.isOnline = false
                    if mac.lastSeenAt == nil { mac.lastSeenAt = Date().addingTimeInterval(-3 * 3600) }
                    return mac
                }
                return team
            }
            if name == "retry-said-once-asleep-empty" { store.workspaces = [] }
            shell.tab = .workspaces
        case "retry-said-once-teammate":
            guard let index = store.teams.firstIndex(where: { $0.id == store.activeTeamID }) else { return }
            let mine = store.teams[index].macs
            store.teams[index].macs.append(MacDevice(id: Self.saidOnceTeammateMacID, name: "Teammate's Mac", isOnline: true,
                                                     ownerUserID: "teammate"))
            // As the live layer has it: this phone's online Macs answered with their lists; the
            // teammate's Mac is never dialed (protocol v1 admits only its owner's phones).
            for mac in mine where mac.isOnline {
                store.handleMacData(.received(count: store.workspaces.filter { $0.macID == mac.id }.count), macID: mac.id)
            }
            store.tracksMacData = true
            // The live layer names it a teammate's (`LiveCoordinator.othersMacs`, from its owner).
            store.teammateMacIDs = [Self.saidOnceTeammateMacID]
            shell.tab = .workspaces
        case "retry-said-once-home-kept":
            // Kept rows on screen, the Mac's own list still on its way (its link connecting).
            MacHomeFeed.shared.seedKeptRowsForDemo(count: 8, macID: "mac-studio")
            shell.tab = .home
        case "retry-said-once-clip":
            shell.tab = .workspaces
            await pause(3)
            waits(on: "ws-zed")
            await pause(3)
            waits(on: "ws-design")
        default:
            break
        }
    }

    private func waits(on workspaceID: String) {
        guard let index = shell.store.workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        shell.store.workspaces[index].needsAttention = true
    }
}
#endif
