#if os(iOS)
import CmuxMobileDesign
import Testing
@testable import CmuxMobileShell

/// PROTOTYPE (`duo.teams`): the team switcher's place on a wide window. Phones and the folded
/// Duo keep the drawer whatever the switch says; the Teams tab shows only in its mode.
@Suite struct WideTeamsTests {
    @Test func thePhoneLayoutAlwaysKeepsTheDrawer() {
        for value in ["drawer", "settings", "tab", "menu", "", "nonsense"] {
            #expect(WideTeams.mode(value, layout: .phone) == .drawer)
        }
    }

    @Test func aWideWindowTakesTheSwitchesMode() {
        #expect(WideTeams.mode("settings", layout: .wide) == .settings)
        #expect(WideTeams.mode("tab", layout: .wide) == .tab)
        #expect(WideTeams.mode("menu", layout: .wide) == .menu)
        #expect(WideTeams.mode("", layout: .wide) == .drawer)
        #expect(WideTeams.mode("nonsense", layout: .wide) == .drawer)
    }

    @Test func theTeamsTabShowsOnlyInItsMode() {
        #expect(!RootTab.shown(feedEnabled: false).contains(.teams))
        #expect(!RootTab.shown(feedEnabled: true).contains(.teams))
        #expect(RootTab.shown(feedEnabled: false, teams: true) == [.chief, .workspaces, .teams, .settings, .search])
    }
}
#endif
