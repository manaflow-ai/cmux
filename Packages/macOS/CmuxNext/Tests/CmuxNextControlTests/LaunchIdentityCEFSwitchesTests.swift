@testable import CmuxNextControl
import Testing

/// The `CMUX_CEF_*` measurement switches a bench arm sets on the app's launch survive the launch strip, so
/// CEFLayerHosting reads them (`dragKeepsAttached`, the resize fence); before, the strip unset them and every
/// such A/B arm measured control. Another cmux's markers do not strip them either: they touch no state root.
@Suite struct LaunchIdentityCEFSwitchesTests {
    @Test func cefSwitchesSurviveTheStrip() {
        let own = ["CMUX_CEF_DRAG_KEEP_ATTACHED": "1", "CMUX_CEF_RESIZE_FENCE": "0"]
        #expect(LaunchIdentity.inheritedKeys(processEnvironment: own, bundledEnvironment: [:]).isEmpty)
        let foreign = own.merging(["CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly"]) { a, _ in a }
        let stripped = Set(LaunchIdentity.inheritedKeys(processEnvironment: foreign, bundledEnvironment: [:]))
        #expect(!stripped.contains("CMUX_CEF_DRAG_KEEP_ATTACHED") && !stripped.contains("CMUX_CEF_RESIZE_FENCE"))
    }

    @Test func otherCmuxVariablesStillGo() {
        let env = ["CMUX_CEF_DRAG_KEEP_ATTACHED": "1", "CMUX_SOMETHING_ELSE": "x"]
        #expect(LaunchIdentity.inheritedKeys(processEnvironment: env, bundledEnvironment: [:]) == ["CMUX_SOMETHING_ELSE"])
    }
}
