import CmuxDomain
import SwiftUI

/// One remembered Mac per team, shared by the Chiefs bar's Mac button and the Workspaces filter:
/// picking a Mac in either shows that Mac in both, and each team keeps its own choice.
///
/// The Workspaces screen keeps its filter under one key (`filterKey`: a Mac's id, or empty for
/// All Macs). This modifier is the only other writer of that key. It keeps a copy per team, puts
/// the active team's copy under the key when the team changes, and focuses a Mac the filter
/// picks (`MacDirectory.focus`), so the Chiefs list follows.
struct SharedMacChoice: ViewModifier {
    let session: any SessionService
    let macs: any MacDirectory
    @AppStorage(MacChoice.filterKey) private var filter = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: session.activeTeamID, initial: true) { old, team in
                guard let team else { return }
                if let remembered = MacChoice.remembered(for: team) {
                    if filter != remembered { filter = remembered }
                } else if old == team {
                    // The first launch with per-team choices: the one choice kept so far was made
                    // in this team.
                    MacChoice.remember(filter, for: team)
                } else if !filter.isEmpty {
                    // A team with no choice yet shows All Macs, not the last team's Mac.
                    filter = ""
                }
            }
            .onChange(of: filter) { _, id in
                if let team = session.activeTeamID { MacChoice.remember(id, for: team) }
                // The Workspaces filter picked a Mac: its Chiefs show too.
                guard !id.isEmpty, macs.offersFocus, id != macs.focusedMacID, macs.mac(id) != nil else { return }
                Task { await macs.focus(id) }
            }
    }
}

/// Where the Mac choice is kept on this phone.
enum MacChoice {
    /// The Workspaces screen's own key for its filter.
    static let filterKey = "cmuxMobile.workspaces.macFilter"

    /// A team's choice: a Mac's id, or empty for All Macs. Nil: nothing chosen in that team yet.
    static func remembered(for team: Team.ID, in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key(team))
    }

    static func remember(_ id: Mac.ID, for team: Team.ID, in defaults: UserDefaults = .standard) {
        defaults.set(id, forKey: key(team))
    }

    /// The Chiefs bar's Mac button picked `id`: it becomes the filter's Mac, and so the team's.
    static func choose(_ id: Mac.ID, in defaults: UserDefaults = .standard) {
        defaults.set(id, forKey: filterKey)
    }

    private static func key(_ team: Team.ID) -> String { "\(filterKey).\(team)" }
}
