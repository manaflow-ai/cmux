public import AppKit

extension ProfileMenuBuilder {
    /// The menu of a surface's active-team chip, as classic cmux's: the teams with the active one checked, then `actions`
    /// (Invite…, Create Team…) around Manage Team & Members…, then who is signed in and Sign Out. A row this build cannot run
    /// is left out.
    public func makeTeamMenu(signedInAs: String?, invite: NSMenuItem, createTeam: NSMenuItem, spec: ProfileMenuSpec = ProfileMenuSpec()) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = true
        let person = signedInAs.map { NSMenuItem(title: $0, action: nil, keyEquivalent: "") }
        let manage = spec.teamManagement.filter { $0.action != "accounts.createTeam" }.compactMap(availableRow)
        for section in [teamRows(), [invite] + manage + [createTeam], [person, authRow(signedIn: true)].compactMap(\.self)] where !section.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            section.forEach(menu.addItem)
        }
        Self.keepOneTextColumn(menu)
        return menu
    }
}
