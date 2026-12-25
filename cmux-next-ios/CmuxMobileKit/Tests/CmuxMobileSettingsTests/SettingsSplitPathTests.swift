import Testing

#if os(iOS)
@testable import CmuxMobileSettings

/// Settings in the `wide` layout (iPhone Duo's inner display): the root rows sit in the list
/// column and the chosen page beside them, as the system Settings app lays out there. One path
/// drives both layouts: its first route is the list's selection, the rest the detail's pushes.
@Suite struct SettingsSplitPathTests {
    @Test func anEmptyPathShowsGeneralWithoutWritingIt() {
        #expect(SettingsSplitPath.shown([]) == .general)
        #expect(SettingsSplitPath.pushes([]).isEmpty)
    }

    @Test func theFirstRouteIsTheListsSelectionAndTheRestIsPushed() {
        let path: [SettingsRoute] = [.terminal, .terminalSizing, .terminalSizingMac("mac-1")]
        #expect(SettingsSplitPath.shown(path) == .terminal)
        #expect(SettingsSplitPath.pushes(path) == [.terminalSizing, .terminalSizingMac("mac-1")])
    }

    @Test func pickingARowShowsThatPageAloneAndDropsWhatWasPushed() {
        #expect(SettingsSplitPath.selecting(.devices) == [.devices])
        #expect(SettingsSplitPath.selecting(nil) == [])
    }

    @Test func aPushInTheDetailKeepsThePageBesideTheList() {
        #expect(SettingsSplitPath.path(shown: .browser, pushes: [.browserSignInsMac("m")]) == [.browser, .browserSignInsMac("m")])
        // A back to the detail's root keeps the row chosen.
        #expect(SettingsSplitPath.path(shown: .browser, pushes: []) == [.browser])
    }

    @Test func aSearchResultsPathOpensTheSamePageInEitherLayout() {
        // Search writes the whole path (SettingsSearchResults); the split shows its first route
        // beside the list and pushes the rest, as the stack pushes all of it.
        let path: [SettingsRoute] = [.general, .feature("x")]
        #expect(SettingsSplitPath.path(shown: SettingsSplitPath.shown(path), pushes: SettingsSplitPath.pushes(path)) == path)
    }
}
#endif
