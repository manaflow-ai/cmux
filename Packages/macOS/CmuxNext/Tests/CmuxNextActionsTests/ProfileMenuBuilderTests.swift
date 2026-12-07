import AppKit
@testable import CmuxNextActions
import Testing

/// The profile menu starts with the current avatar row. A separate "Profiles"
/// header and checkmark add chrome without helping when there is one profile.
@MainActor
struct ProfileMenuBuilderTests {
    @Test func currentProfileIsTheFirstRowWithItsAvatar() {
        let avatar = NSImage(size: NSSize(width: 16, height: 16))
        let menu = ProfileMenuBuilder(registry: .standard()).make(
            profile: ProfileMenuProfile(name: "Default"), avatar: avatar)

        let first = menu.items.first
        #expect(first?.title == "Default")
        #expect(first?.identifier?.rawValue == "profileMenu.currentProfile")
        #expect(first?.state == .off)
        #expect(first?.image?.size == avatar.size)
        #expect(!menu.items.contains { $0.title == "Profiles" })
    }

    /// Check for Updates… sits under Settings, as in the app menu (Austin 2026-10-20).
    @Test func checkForUpdatesFollowsSettings() throws {
        let registry = ActionRegistry.standard()
        registry.bind("openSettings") {}
        registry.bind("palette.checkForUpdates") {}
        let menu = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        let settings = try #require(menu.items.firstIndex { $0.identifier?.rawValue == "cmux.action.openSettings" })
        let updates = menu.items[settings + 1]
        #expect(updates.identifier?.rawValue == "cmux.action.palette.checkForUpdates")
        #expect(updates.title == "Check for Updates…")
        #expect(updates.representedObject as? String == "palette.checkForUpdates")
    }

    /// One settings area (David Beyer, 2026-11-20: "Personalization and Settings are redundant"): the menu has no
    /// second Personalization… row beside Settings…, even in a build that binds `appearance.personalize` (it opens
    /// Settings > Appearance).
    @Test func oneSettingsRow() throws {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["appearance.personalize", "openSettings"] { registry.bind(id) {} }
        let menu = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        let ids = menu.items.map { $0.identifier?.rawValue }
        #expect(ids.contains("cmux.action.openSettings"))
        #expect(!ids.contains("cmux.action.appearance.personalize"))
        #expect(!menu.items.contains { $0.title == "Personalization…" })
    }

    /// The signed-in person leads the menu: their picture on their name's row, clicking opens Settings > Accounts,
    /// with no submenu.
    @Test func thePersonLeadsWithTheirAvatar() throws {
        let registry = ActionRegistry.standard()
        registry.bind("openSettings") {}
        registry.bind("accounts.show") {}
        let builder = ProfileMenuBuilder(registry: registry)
        let menu = builder.make(profile: ProfileMenuProfile(name: "Default"))
        let picture = NSImage(size: NSSize(width: 14, height: 14))
        builder.addAccountRows(to: menu, who: ["Sample User", "user@example.com"], avatar: picture)
        let first = try #require(menu.items.first)
        #expect(first.identifier?.rawValue == "profileMenu.person")
        #expect(first.title == "Sample User")
        #expect(first.image === picture)
        #expect(first.submenu == nil)
        #expect(ActionRegistry.menuRun(of: first)?.id == "accounts.show")
        // The email is the person row's second line where the system draws one (macOS 14.4).
        if #available(macOS 14.4, *) { #expect(first.subtitle == "user@example.com") }
        // Who it is takes the profile's place: one account row.
        #expect(!menu.items.contains { $0.identifier?.rawValue == "profileMenu.currentProfile" })
    }

    /// Usage sits alongside Settings… and Check for Updates… when available, and drops out when unavailable.
    /// Redundant Cloud, Extensions and History rows stay out of the default bottom-left menu.
    @Test func usageShowsWhenAvailableAndRedundantRowsStayOut() throws {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["openSettings", "chief.openUsage", "palette.checkForUpdates", "palette.openCloudPane",
                             "browser.extensions.manage", "history.show"] { registry.bind(id) {} }
        let menu = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        let ids = menu.items.compactMap { $0.identifier?.rawValue }
        let settings = try #require(ids.firstIndex(of: "cmux.action.openSettings"))
        #expect(ids[settings + 1] == "cmux.action.chief.openUsage")
        #expect(ids[settings + 2] == "cmux.action.palette.openCloudPane")
        #expect(ids[settings + 3] == "cmux.action.palette.checkForUpdates")
        #expect(!menu.items.contains { ["Extensions", "History"].contains($0.title) })

        registry.bindUnavailable("chief.openUsage", reason: "No local Chief")
        let without = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        #expect(!without.items.contains { $0.identifier?.rawValue == "cmux.action.chief.openUsage" })
    }

    /// The signed-in menu stays concise: person row (opens Settings > Accounts), active Team Management submenu
    /// right under it, New Workspace (⌘N) and New Window (⇧⌘N), Settings…, Usage, Cloud, Check for Updates…, then Help and
    /// Sign Out. Redundant Extensions, History and buried browser profile CRUD rows are gone.
    @Test func theSignedInMenuIsShortLikeCodex() throws {
        let menu = Self.signedInMenu()
        let outline = menu.items.map { $0.isSeparatorItem ? "|" : $0.title }
        #expect(outline == [
            "Sample User", "cmux-lab", "|",
            "New Workspace", "New Window", "|",
            "Settings…", "Usage", "Cloud", "Check for Updates…", "|",
            "Help", "Sign Out",
        ])
        #expect(menu.items.first?.identifier?.rawValue == "profileMenu.person")
        #expect(menu.items[1].identifier?.rawValue == "profileMenu.teamMenu")
        for gone in ["Extensions", "History", "Cloud", "Show Chief", "Show Chief Pet", "Hide Chief Pet",
                     "Bookmarks", "Downloads", "Developers", "New Tab", "Incognito Window", "Default"] {
            #expect(!outline.contains(gone), "\(gone) is still in the account menu")
        }
        let help = try #require(menu.items.first { $0.identifier?.rawValue == "profileMenu.help" }?.submenu)
        #expect(help.items.contains { $0.identifier?.rawValue == "cmux.action.help.documentation" })
        // Every non-separator top-level row carries an icon or avatar (no phantom left indents).
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil })
    }

    /// New Workspace and New Window show their shortcuts (⌘N, ⇧⌘N), as the File menu does, and run the File menu's
    /// own actions.
    @Test func newWorkspaceAndNewWindowShowTheirShortcuts() throws {
        let menu = Self.signedInMenu()
        let workspace = try #require(menu.items.first { $0.title == "New Workspace" })
        #expect(workspace.representedObject as? String == "newTab")
        #expect(workspace.keyEquivalent == "n" && workspace.keyEquivalentModifierMask == [.command])
        #expect(workspace.image != nil)
        let window = try #require(menu.items.first { $0.title == "New Window" })
        #expect(window.representedObject as? String == "newWindow")
        #expect(window.keyEquivalent == "n" && window.keyEquivalentModifierMask == [.command, .shift])
        #expect(window.image != nil)
    }

    /// Teams live in a dedicated top-level Team Management submenu row right under the signed-in person row:
    /// active team name, icon, quiet subtitle, opening team switcher rows + separator + bound management actions.
    /// Buried browser profile CRUD actions are gone.
    @Test func teamManagementSubmenuSitsUnderThePersonRow() throws {
        let menu = Self.signedInMenu()
        let person = try #require(menu.items.first)
        #expect(person.identifier?.rawValue == "profileMenu.person")
        #expect(person.submenu == nil)
        #expect(ActionRegistry.menuRun(of: person)?.id == "accounts.show")

        let teamRow = menu.items[1]
        #expect(teamRow.identifier?.rawValue == "profileMenu.teamMenu")
        #expect(teamRow.title == "cmux-lab")
        #expect(teamRow.image != nil)
        if #available(macOS 14.4, *) { #expect(teamRow.subtitle == "Team · NEXT Max") }

        let submenu = try #require(teamRow.submenu)
        let teams = submenu.items.filter { $0.identifier?.rawValue == "profileMenu.team" }
        #expect(teams.map(\.title) == ["cmux", "cmux-lab"])
        #expect(teams.map(\.state) == [.off, .on])
        if #available(macOS 14.4, *) { #expect(teams.allSatisfy { $0.subtitle == nil }) }
        let run = try #require(ActionRegistry.menuRun(of: teams[1]))
        #expect(run.id == "openTeamPicker")
        #expect(run.arguments["team"] == .string("lab"))

        let outline = submenu.items.map { $0.isSeparatorItem ? "|" : $0.title }
        #expect(outline == [
            "cmux", "cmux-lab", "|",
            "Manage Team & Members…", "Billing…", "Create Team…",
        ])
        let managementIDs = submenu.items.dropFirst(3).compactMap { ActionRegistry.menuRun(of: $0)?.id }
        #expect(managementIDs == ["accounts.show", "billing.openPortal", "accounts.createTeam"])
        #expect(submenu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil })

        // Buried browser profile CRUD is completely removed from the signed-in menu.
        let allIDs = (menu.items + submenu.items).compactMap { ActionRegistry.menuRun(of: $0)?.id.rawValue }
        for gone in ["browserProfile.rename", "browserProfile.setColor", "browserProfile.setIcon", "browserProfile.manageExtensions"] {
            #expect(!allIDs.contains(gone), "\(gone) should not be in the signed-in account menu")
        }
    }

    /// Management actions not bound in the registry are omitted from the Team submenu without leaving stray separators.
    @Test func unboundTeamManagementActionsAreOmitted() throws {
        let registry = ActionRegistry.standard()
        registry.bind("openTeamPicker") {}
        registry.argumentSuggestions = { source in
            guard source == ActionSuggestions.cloudTeams else { return [] }
            return [ActionEnumCase(value: "cmux", title: "cmux", subtitle: "Team", symbol: "person.2")]
        }
        registry.choiceState = { id, _ in id == "openTeamPicker" ? "cmux" : nil }
        let builder = ProfileMenuBuilder(registry: registry)
        let menu = builder.make(profile: ProfileMenuProfile(name: "Default"))
        builder.addAccountRows(to: menu, who: ["Sample User"])
        let submenu = try #require(menu.items.first { $0.identifier?.rawValue == "profileMenu.teamMenu" }?.submenu)
        #expect(submenu.items.map(\.title) == ["cmux"])
        #expect(submenu.items.last?.isSeparatorItem == false)
    }

    /// Signed in with two teams, every row of the spec bound.
    private static func signedInMenu() -> NSMenu {
        let registry = ActionRegistry.standard()
        let ids: [ActionID] = ["home.openChief", "palette.toggleSetting", "palette.openCloudPane", "openSettings",
                               "chief.openUsage", "palette.checkForUpdates", "accounts.show", "billing.openPortal",
                               "accounts.createTeam", "openTeamPicker", "palette.auth.signOut",
                               "help.documentation", "palette.searchShortcuts", "updates.whatsNew", "sendFeedback",
                               "browserProfile.rename", "newTab", "newWindow", "browser.extensions.manage",
                               "browser.extensions.webStore", "browser.extensions.loadUnpacked", "history.show",
                               "recentlyClosed", "history.reopen", "history.clear"]
        for id in ids { registry.bind(id) {} }
        registry.argumentSuggestions = { source in
            guard source == ActionSuggestions.cloudTeams else { return [] }
            return [ActionEnumCase(value: "cmux", title: "cmux", subtitle: "Team", symbol: "person.2"),
                    ActionEnumCase(value: "lab", title: "cmux-lab", subtitle: "Team · NEXT Max", symbol: "person.2")]
        }
        registry.choiceState = { id, _ in id == "openTeamPicker" ? "lab" : nil }
        let builder = ProfileMenuBuilder(registry: registry)
        let menu = builder.make(profile: ProfileMenuProfile(name: "Default"))
        builder.addAccountRows(to: menu, who: ["Sample User", "user@example.com"])
        return menu
    }
}
