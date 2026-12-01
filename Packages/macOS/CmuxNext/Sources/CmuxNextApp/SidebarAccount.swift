import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextDesign
import CmuxNextSidebar
import Foundation

/// The signed-in cmux user on the sidebar's profile control: their picture or
/// initials on the control, and who is signed in, on which team, with Sign Out in its menu.
struct SidebarAccount: Hashable {
    /// The display name, else the email.
    var name: String
    var email: String?
    var imageData: Data?
    /// The selected cmux team's name; the menu bar's team row opens the team picker.
    var team: String?

    /// Nil without a name or email to show.
    init?(name: String?, email: String?, imageData: Data? = nil, team: String? = nil) {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let shown = [trimmedName, trimmedEmail].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return nil }
        self.name = shown
        self.email = trimmedEmail.flatMap { $0 == shown || $0.isEmpty ? nil : $0 }
        self.imageData = imageData
        self.team = team.flatMap { $0.isEmpty ? nil : $0 }
    }

    var avatar: SidebarAvatar { .account(name: name, email: email, imageData: imageData) }

    /// The menu bar menu's account rows: the name, then the email, then the team with its icon.
    func menuBarAccount(teamSymbol: String) -> MenuBarMenuState.Account { MenuBarMenuState.Account(lines: [name, email].compactMap(\.self), team: team, teamSymbol: teamSymbol) }

    /// Adds the account rows to the profile menu (`ProfileMenuBuilder.addAccountRows`); `accountFirst`: the account menu.
    @MainActor static func addRows(to menu: NSMenu, account: SidebarAccount?, registry: ActionRegistry, accountFirst: Bool = false) {
        ProfileMenuBuilder(registry: registry)
            .addAccountRows(to: menu, who: account.map { [$0.name, $0.email].compactMap(\.self) },
                            avatar: account?.avatar.image(diameter: Double(Metrics.smallIconSize)), signInBackend: nil, accountFirst: accountFirst)
    }
}
