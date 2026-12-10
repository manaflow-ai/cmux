#if os(iOS)
@testable import CmuxMobileShell
import Testing

/// Named UI states for screenshots (CMUX-2258): `-CmuxState NAME` is the catalog's flags for NAME.
@Suite struct UIStatesTests {
    @Test func aStateIsItsFlagsAndNeverRestoresTheLastPlace() {
        let options = ShellLaunchOptions(arguments: ["app", "-CmuxState", "settings.notifications"])
        #expect(options.settingsPage == "notifications")
        #expect(!options.restoresLastLocation)
        #expect(UIStates.expand(["app", "-CmuxState", "tab.feed,sidebar.open", "-x"])
            == ["app", "-cmux-mobile-tab", "feed", "-cmux-mobile-sidebar-open", "-x", "-cmux-mobile-no-restore"])
        #expect(UIStates.expand(["app", "-other"]) == ["app", "-other"], "no state: the arguments as given")
        #expect(UIStates.expand(["app", "-CmuxState", "no.such"]) == ["app", "-cmux-mobile-no-restore"])
    }

    @Test func setupStatesOpenSetupOnTheirPage() {
        let options = ShellLaunchOptions(arguments: ["app", "-CmuxState", "setup.connect-mac-asking"])
        #expect(options.forceSetup)
        #expect(options.setupStep == "pairMac")
        #expect(options.setupApproval == "asking")
    }

    /// Every state names something the app knows: one name each, a tab the bar has, a recorded fixture
    /// the demo driver runs, and paths under `cmux-next-ios/` that `scripts/ui-states.py` can match.
    @Test func theCatalogNamesOnlyWhatTheAppKnows() {
        let names = UIStates.catalog.map(\.name)
        #expect(Set(names).count == names.count, "one entry per name")
        for state in UIStates.catalog {
            let args = state.arguments
            if let at = args.firstIndex(of: "-cmux-mobile-tab") { #expect(RootTab(rawValue: args[at + 1]) != nil, "\(state.name)") }
            if let at = args.firstIndex(of: "-cmux-mobile-demo") { #expect(DemoDriver.names.contains(args[at + 1]), "\(state.name)") }
            #expect(!state.touches.isEmpty && state.touches.allSatisfy { $0.hasSuffix("/") && !$0.hasPrefix("/") }, "\(state.name)")
        }
    }
}
#endif
