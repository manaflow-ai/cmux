import CmuxMobileModel
import CmuxMobileSettings
import Testing
@testable import CmuxMobileShell

#if os(iOS)
/// Settings' depth and its tab's second tap in the `wide` layout, where the path's first route is
/// the page beside the list (`SettingsScreen`'s split), not a push: the Teams drawer's edge pan and
/// the second tap treat it as the root, as the phone layout treats its list.
@MainActor @Suite struct SettingsSplitDepthTests {
    @Test func thePhoneLayoutCountsEveryPush() {
        #expect(ShellModel.settingsDepth([], split: false) == 0)
        #expect(ShellModel.settingsDepth([.terminal], split: false) == 1)
        #expect(ShellModel.settingsDepth([.terminal, .terminalSizing], split: false) == 2)
    }

    @Test func thePageBesideTheListIsNotAPush() {
        #expect(ShellModel.settingsDepth([], split: true) == 0)
        #expect(ShellModel.settingsDepth([.terminal], split: true) == 0)
        #expect(ShellModel.settingsDepth([.terminal, .terminalSizing], split: true) == 1)
    }

    @Test func aSecondTapGoesBackToTheRootOrToThePageBesideTheList() {
        #expect(ShellModel.settingsRoot([.terminal, .terminalSizing], split: false) == [])
        #expect(ShellModel.settingsRoot([.terminal, .terminalSizing], split: true) == [.terminal])
        #expect(ShellModel.settingsRoot([], split: true) == [])
    }
}
#endif
