#if os(iOS)
import Testing
@testable import CmuxMobileShell

/// PROTOTYPE (`duo.teams`): where team switching lives, on every layout. The team menu with the
/// team list in Settings is the default; the Teams tab shows only in its mode.
@Suite struct WideTeamsTests {
    @Test func everyLayoutTakesTheSwitchesMode() {
        #expect(WideTeams.mode("settings") == .settings)
        #expect(WideTeams.mode("tab") == .tab)
        #expect(WideTeams.mode("menu") == .menu)
        #expect(WideTeams.mode("drawer") == .drawer)
    }

    /// The team menu, with the team list in Settings, replaces the drawer.
    @Test func theDefaultIsTheTeamMenu() {
        #expect(WideTeams.mode("") == .menu)
        #expect(WideTeams.mode("nonsense") == .menu)
    }

    @Test func settingsListsTheTeamsInTheMenuAndSettingsModes() {
        #expect(WideTeams.menu.listsTeamsInSettings)
        #expect(WideTeams.settings.listsTeamsInSettings)
        #expect(!WideTeams.drawer.listsTeamsInSettings)
        #expect(!WideTeams.tab.listsTeamsInSettings)
    }

    @Test func theTeamsTabShowsOnlyInItsMode() {
        #expect(!RootTab.shown(feedEnabled: false).contains(.teams))
        #expect(!RootTab.shown(feedEnabled: true).contains(.teams))
        #expect(RootTab.shown(feedEnabled: false, teams: true) == [.chief, .workspaces, .teams, .settings, .search])
    }
}
#endif
