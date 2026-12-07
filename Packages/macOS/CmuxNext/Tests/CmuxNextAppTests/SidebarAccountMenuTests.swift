import AppKit
import CmuxNextActions
import CmuxNextCloud
@testable import CmuxNextApp
import Testing

/// The account menu at the sidebar's bottom left (PRIORITIES 1.14), laid out as the Codex app's (Lawrence,
/// 2026-11-23): signed in, who it is leads, a row whose chevron opens every team the account may work in (the
/// active one checked) and Accounts…; Sign Out at the end. Leo, 2026-11-09: "i guess is team? it's kinda hard to
/// realize tho" and, of the greyed email, "but does this not mean it's already connected?"
@MainActor
struct SidebarAccountMenuTests {
    static func registry() -> ActionRegistry {
        let registry = ActionRegistry.standard()
        registry.bind("openTeamPicker") {}
        registry.bind("accounts.show") {}
        registry.argumentSuggestions = { source in
            source == ActionSuggestions.cloudTeams
                ? [ActionEnumCase(value: "t1", title: "cmux", subtitle: "Team · Team plan", symbol: "person.2"),
                   ActionEnumCase(value: "t2", title: "leo@example.com's Team", subtitle: "Team", symbol: "person.2"),
                   ActionEnumCase(value: "t3", title: "Personal", subtitle: "ada@example.com", symbol: "person")]
                : []
        }
        registry.choiceState = { id, _ in id == "openTeamPicker" ? "t1" : nil }
        return registry
    }

    @Test func signedInShowsPersonAndTeamManagementSubmenu() throws {
        let menu = NSMenu()
        let account = try #require(SidebarAccount(name: "Ada Lovelace", email: "ada@example.com", team: "cmux"))
        SidebarAccount.addRows(to: menu, account: account, registry: Self.registry())

        let person = try #require(menu.items.first)
        #expect(person.identifier?.rawValue == "profileMenu.person")
        #expect(person.title == "Ada Lovelace")
        if #available(macOS 14.4, *) { #expect(person.subtitle == "ada@example.com") }
        // Clicking the signed-in person row opens Settings > Accounts directly (no submenu).
        #expect(person.isEnabled)
        #expect(person.submenu == nil)
        #expect(ActionRegistry.menuRun(of: person)?.id == "accounts.show")

        let teamRow = try #require(menu.items.first { $0.identifier?.rawValue == "profileMenu.teamMenu" })
        #expect(teamRow.title == "cmux")
        if #available(macOS 14.4, *) { #expect(teamRow.subtitle == "Team · Team plan") }
        let submenu = try #require(teamRow.submenu, "active team opens no submenu")
        #expect(!menu.items.contains { $0.identifier?.rawValue == "profileMenu.team" }, "individual team switcher rows stay inside the Team submenu")

        let teams = submenu.items.filter { $0.identifier?.rawValue == "profileMenu.team" }
        #expect(teams.map(\.title) == ["cmux", "leo@example.com's Team", "Personal"])
        // Exactly one row carries the checkmark: the active team.
        #expect(teams.filter { $0.state == .on }.map(\.title) == ["cmux"])
        #expect(submenu.items.filter { $0.state == .on }.count == 1)
        // The person's own team is a normal, selectable row like the others.
        let personal = try #require(teams.last)
        #expect(personal.isEnabled && personal.action != nil && personal.image != nil)
        // One line each: every switcher row there is a team.
        if #available(macOS 14.4, *) { #expect(teams.allSatisfy { $0.subtitle == nil }) }
        #expect(submenu.items.last?.representedObject as? String == "accounts.show")
        #expect(menu.items.last?.representedObject as? String == "palette.auth.signOut")
    }

    @Test func noTeamNoTeamRow() throws {
        let menu = NSMenu()
        let account = try #require(SidebarAccount(name: "Ada Lovelace", email: nil, team: ""))
        SidebarAccount.addRows(to: menu, account: account, registry: .standard())
        #expect(!menu.items.contains { $0.identifier?.rawValue == "profileMenu.team" })
        #expect(!menu.items.contains { $0.identifier?.rawValue == "profileMenu.teamMenu" })
    }

    /// The footer shows the avatar alone (Leo 2026-10-21: "remove the email name area, just make
    /// it a good icon"): the email moves to its tooltip, and the initials sit on the theme accent.
    @Test func theAccountAvatarSaysTheEmailOnHoverAndWearsTheAccent() throws {
        let named = try #require(SidebarAccount(name: "Ada Lovelace", email: "ada@example.com"))
        #expect(named.avatar.toolTip == "ada@example.com")
        #expect(named.avatar.initial == "AL")
        #expect(named.avatar.color == nil, "no profile color: the theme accent")
        let emailOnly = try #require(SidebarAccount(name: nil, email: "leo@cmux.com"))
        #expect(emailOnly.avatar.toolTip == "leo@cmux.com")
        #expect(emailOnly.avatar.initial == "L")
    }

    /// Production cmux.com shows a plain Sign In row with no backend subtitle; dev backends keep the line.
    @Test func productionSignInOmitsBackendSubtitleWhileDevKeepsIt() throws {
        let registry = ActionRegistry.standard()
        registry.bind("palette.auth.signIn") {}
        let prodMenu = NSMenu()
        SidebarAccount.addRows(
            to: prodMenu,
            account: nil,
            registry: registry,
            backend: CloudConfiguration.BackendLabel(kind: "production", title: "cmux.com", detail: nil),
        )
        let prodSignIn = try #require(prodMenu.items.first { $0.representedObject as? String == "palette.auth.signIn" })
        if #available(macOS 14.4, *) { #expect(prodSignIn.subtitle == nil) }

        let devMenu = NSMenu()
        SidebarAccount.addRows(
            to: devMenu,
            account: nil,
            registry: registry,
            backend: CloudConfiguration.BackendLabel(kind: "development", title: "Development backend", detail: "dev.cmux.dev"),
        )
        let devSignIn = try #require(devMenu.items.first { $0.representedObject as? String == "palette.auth.signIn" })
        if #available(macOS 14.4, *) { #expect(devSignIn.subtitle?.contains("dev.cmux.dev") == true) }
    }
}
