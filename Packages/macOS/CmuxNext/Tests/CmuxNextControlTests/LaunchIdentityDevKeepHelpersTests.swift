@testable import CmuxNextControl
import Testing

/// `CMUX_DEV_KEEP_HELPERS=1` on a tagged DEV build's launch (DevBuildReaper, issue 55842) survives the launch strip,
/// so the app starts no `__dev-reaper` and its terminals outlive its exit. Stripped, the relaunch bench's terminals
/// all ended at the app's exit (ask-f9684bc5a1).
@Suite struct LaunchIdentityDevKeepHelpersTests {
    @Test func theKeepHelpersSwitchSurvivesTheStrip() {
        #expect(LaunchIdentity.devKeepHelpersKey == "CMUX_DEV_KEEP_HELPERS")
        let own = [LaunchIdentity.devKeepHelpersKey: "1"]
        #expect(LaunchIdentity.inheritedKeys(processEnvironment: own, bundledEnvironment: [:]).isEmpty)
        let foreign = [LaunchIdentity.devKeepHelpersKey: "1", "CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly"]
        #expect(!LaunchIdentity.inheritedKeys(processEnvironment: foreign, bundledEnvironment: [:])
            .contains(LaunchIdentity.devKeepHelpersKey))
    }
}
