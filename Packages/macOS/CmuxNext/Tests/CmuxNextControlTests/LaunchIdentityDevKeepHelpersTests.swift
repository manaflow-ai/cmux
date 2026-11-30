@testable import CmuxNextControl
import Testing

/// `CMUX_DEV_KEEP_HELPERS=1` reaches `DevBuildReaper.current` after the launch strip, also when another cmux's
/// terminal started the launch: it only stops this process from starting its reaper. Stripped, a tagged DEV build
/// started the reaper anyway, which ended the daemon at quit, and the relaunch bench measured no warm or update
/// relaunch (cmux#24569: "a DEV reaper of the build still runs, so it ends the daemon this relaunch would find").
@Suite struct LaunchIdentityDevKeepHelpersTests {
    @Test func theSwitchSurvivesTheStrip() {
        let own = [LaunchIdentity.devKeepHelpersKey: "1"]
        #expect(LaunchIdentity.inheritedKeys(processEnvironment: own, bundledEnvironment: [:]).isEmpty)
        let foreign = [LaunchIdentity.devKeepHelpersKey: "1", "CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly"]
        #expect(!LaunchIdentity.inheritedKeys(processEnvironment: foreign, bundledEnvironment: [:]).contains(LaunchIdentity.devKeepHelpersKey))
    }

    @Test func theNameIsTheOneTheReaperReads() {
        #expect(LaunchIdentity.devKeepHelpersKey == "CMUX_DEV_KEEP_HELPERS")
    }
}
