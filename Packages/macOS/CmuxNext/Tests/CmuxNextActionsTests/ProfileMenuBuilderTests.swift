import AppKit
@testable import CmuxNextActions
import Testing

/// The sidebar profile menu opens straight into actions when signed out (no redundant "Default"
/// profile header), keeps New Workspace and New Window, groups Settings… / Cloud / Usage /
/// Appearance › / Send Feedback / Help › / Check for Updates…, and puts Switch Team ›
/// above destructive red Sign Out at the bottom when signed in.
@MainActor
struct ProfileMenuBuilderTests {
    @Test func signedOutOmitsPlaceholderDefaultProfileRow() {
        let registry = ActionRegistry.standard()
        registry.bind("newTab") {}
        registry.bind("openSettings") {}
        let avatar = NSImage(size: NSSize(width: 16, height: 16))
        let menu = ProfileMenuBuilder(registry: registry).make(
            profile: ProfileMenuProfile(name: "Default"), avatar: avatar)

        #expect(menu.items.first?.identifier?.rawValue == "cmux.action.newTab")
        #expect(!menu.items.contains { $0.identifier?.rawValue == "profileMenu.currentProfile" })
        #expect(!menu.items.contains { $0.title == "Default" || $0.title == "Profiles" })
    }

    /// Check for Updates… is a top-level row right under Help › (https://github.com/manaflow-ai/cmux/issues/82854), not
    /// tucked inside Help: one click from the footer, running the app menu's own updater action.
    @Test func checkForUpdatesIsATopLevelRowUnderHelp() throws {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["openSettings", "help.documentation", "palette.checkForUpdates"] { registry.bind(id) {} }
        let menu = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        let index = try #require(menu.items.firstIndex { $0.identifier?.rawValue == "cmux.action.palette.checkForUpdates" })
        let updates = menu.items[index]
        #expect(updates.title == "Check for Updates…")
        #expect(updates.image != nil)
        #expect(updates.submenu == nil)
        #expect(ActionRegistry.menuRun(of: updates)?.id == "palette.checkForUpdates")
        #expect(menu.items[index - 1].identifier?.rawValue == "profileMenu.help")
        let help = try #require(menu.items[index - 1].submenu)
        #expect(!help.items.contains { $0.identifier?.rawValue == "cmux.action.palette.checkForUpdates" })
    }

    /// The account menu (`sidebar.profileMenu.style: "account"`) keeps app rows out of its top level: Check for
    /// Updates… stays inside its Help ›.
    @Test func accountMenuKeepsCheckForUpdatesInsideHelp() throws {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["accounts.show", "openSettings", "help.documentation", "palette.checkForUpdates"] {
            registry.bind(id) {}
        }
        let menu = ProfileMenuBuilder(registry: registry).makeAccount(who: ["Sample User", "user@example.com"])
        #expect(!menu.items.contains { $0.identifier?.rawValue == "cmux.action.palette.checkForUpdates" })
        let help = try #require(menu.items.first { $0.identifier?.rawValue == "profileMenu.help" }?.submenu)
        #expect(help.items.contains { $0.identifier?.rawValue == "cmux.action.palette.checkForUpdates" })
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
        #expect(!menu.items.contains { $0.identifier?.rawValue == "profileMenu.currentProfile" })
    }

    /// Sign In stays a single plain row in the default profile menu.
    @Test func signInHasNoSubtitle() throws {
        let registry = ActionRegistry.standard()
        registry.bind("openSettings") {}
        registry.bind("palette.auth.signIn") {}
        let menu = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        ProfileMenuBuilder(registry: registry).addAccountRows(to: menu, who: nil)
        let signIn = try #require(menu.items.first { $0.identifier?.rawValue == "cmux.action.palette.auth.signIn" })
        if #available(macOS 14.4, *) { #expect(signIn.subtitle == nil) }
        #expect(!menu.items.contains { $0.identifier?.rawValue == "profileMenu.signInBackend" })
    }

    /// Cloud and Usage sit alongside Settings… when available, and drop out when unavailable.
    /// Redundant Extensions and History rows stay out of the default bottom-left menu.
    /// Usage runs `usage.open` (Usage & Billing, every build).
    @Test func cloudAndUsageShowWhenAvailableAndRedundantRowsStayOut() throws {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["openSettings", "chief.openUsage", "palette.checkForUpdates", "palette.openCloudPane",
                             "browser.extensions.manage", "history.show"] { registry.bind(id) {} }
        Self.registerUsage(registry)
        let menu = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        let ids = menu.items.compactMap { $0.identifier?.rawValue }
        let settings = try #require(ids.firstIndex(of: "cmux.action.openSettings"))
        #expect(ids[settings + 1] == "cmux.action.palette.openCloudPane")
        #expect(ids[settings + 2] == "cmux.action.usage.open")
        #expect(menu.items[settings + 2].title == "Usage")
        #expect(!ids.contains("cmux.action.chief.openUsage"))
        #expect(!menu.items.contains { ["Extensions", "History"].contains($0.title) })

        // No local Chief (Release): the Chief's action is unavailable, and Usage & Billing still shows.
        registry.bindUnavailable("chief.openUsage", reason: "No local Chief")
        let release = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        #expect(release.items.contains { $0.identifier?.rawValue == "cmux.action.usage.open" })
    }

    /// An app whose pinned action catalog has no `usage.open` yet keeps the row on the Chief's action, which
    /// opens the same page; with no local Chief either, the row is left out as before.
    @Test func usageFallsBackToTheChiefsActionUntilTheCatalogHasUsageOpen() throws {
        // A catalog without `usage.open` (an app pinned before it): built so, the fallback always runs.
        let registry = ActionRegistry(catalog: ActionCatalog.all.filter { $0.id != "usage.open" },
                                      aliases: ActionCatalog.legacyAliases)
        #expect(registry.action(for: "usage.open") == nil)
        for id: ActionID in ["openSettings", "chief.openUsage", "palette.openCloudPane"] { registry.bind(id) {} }
        let menu = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        let usage = try #require(menu.items.first { $0.identifier?.rawValue == "cmux.action.chief.openUsage" })
        #expect(usage.title == "Usage")
        registry.bindUnavailable("chief.openUsage", reason: "No local Chief")
        let without = ProfileMenuBuilder(registry: registry).make(profile: ProfileMenuProfile(name: "Default"))
        #expect(!without.items.contains { $0.identifier?.rawValue == "cmux.action.chief.openUsage" })
    }

    /// Binds `usage.open` whether or not the pinned catalog has it yet (the app binds it in ChiefUsagePageTab).
    static func registerUsage(_ registry: ActionRegistry) {
        if registry.bind("usage.open", invoke: { _ in }) { return }
        registry.register(Action(id: "usage.open", title: "Usage & Billing") {})
    }

    /// The signed-in menu stays concise: person row (opens Settings > Accounts), New Workspace (⌘N) and
    /// New Window (⇧⌘N), Settings… / Cloud / Usage / Appearance › / Send Feedback / Help › / Check for Updates…, then
    /// Switch Team › above destructive red Sign Out.
    @Test func theSignedInMenuIsShortLikeCodex() throws {
        let menu = Self.signedInMenu()
        let outline = menu.items.map { $0.isSeparatorItem ? "|" : $0.title }
        #expect(outline == [
            "Sample User", "|",
            "New Workspace", "New Window", "|",
            "Settings…", "Cloud", "Usage", "Appearance", "Send Feedback", "Help", "Check for Updates…", "|",
            "Switch Team", "Sign Out",
        ])
        #expect(menu.items.first?.identifier?.rawValue == "profileMenu.person")
        let appearance = try #require(menu.items.first { $0.identifier?.rawValue == "profileMenu.appearance" }?.submenu)
        #expect(appearance.items.map(\.title) == ["Match System", "Light", "Dark"])
        #expect(appearance.items.filter { $0.state == .on }.count == 1)
        let help = try #require(menu.items.first { $0.identifier?.rawValue == "profileMenu.help" }?.submenu)
        #expect(help.items.contains { $0.identifier?.rawValue == "cmux.action.help.documentation" })
        #expect(!help.items.contains { $0.identifier?.rawValue == "cmux.action.palette.checkForUpdates" })
        let signOut = try #require(menu.items.last)
        #expect(signOut.identifier?.rawValue == "cmux.action.palette.auth.signOut")
        #expect(signOut.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed)
        for gone in ["Extensions", "History", "Show Chief", "Show Chief Pet", "Hide Chief Pet",
                     "Bookmarks", "Downloads", "Developers", "New Tab", "Incognito Window", "Default"] {
            #expect(!outline.contains(gone), "\(gone) is still in the top-level account menu")
        }
        // Every non-separator top-level row carries an icon or avatar (no phantom left indents).
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil })
        #expect(!help.items.contains { $0.identifier?.rawValue == "cmux.action.sendFeedback" })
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

    /// Switch Team › sits in the bottom session cluster right above Sign Out: opening team switcher rows +
    /// separator + bound management actions. Buried browser profile CRUD actions are gone.
    @Test func teamManagementSubmenuSitsAboveSignOut() throws {
        let menu = Self.signedInMenu()
        let person = try #require(menu.items.first)
        #expect(person.identifier?.rawValue == "profileMenu.person")
        #expect(person.submenu == nil)
        #expect(ActionRegistry.menuRun(of: person)?.id == "accounts.show")

        let teamIdx = try #require(menu.items.firstIndex { $0.identifier?.rawValue == "profileMenu.teamMenu" })
        let teamRow = menu.items[teamIdx]
        #expect(teamRow.title == "Switch Team")
        #expect(teamRow.image != nil)
        #expect(menu.items[teamIdx + 1].identifier?.rawValue == "cmux.action.palette.auth.signOut")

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
                               "appearance.mode.system", "appearance.mode.light", "appearance.mode.dark",
                               "help.documentation", "palette.searchShortcuts", "updates.whatsNew", "sendFeedback",
                               "browserProfile.rename", "newTab", "newWindow", "browser.extensions.manage",
                               "browser.extensions.webStore", "browser.extensions.loadUnpacked", "history.show",
                               "recentlyClosed", "history.reopen", "history.clear"]
        for id in ids { registry.bind(id) {} }
        registerUsage(registry)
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
