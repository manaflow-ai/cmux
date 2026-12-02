import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextControl
import CmuxNextDesign
import Foundation
import Testing

/// The in-tree pages switch in the environment (`CMUX_IN_TREE_PAGES=1|0`, for benches and harnesses) reaches the
/// launch latch: `main` strips inherited cmux variables first (`LaunchIdentity.stripInheritedEnvironment`), and the
/// strip took every `CMUX*` key, this one too. So a bench's IN launch came up with in-tree pages off (the speed A/B
/// at e67776ff on cmux19: `asked 1, in_tree off`), and only the `in-tree-pages` tag prefix (since retired: the mode is
/// on by default) ever turned them on.
struct InTreePagesLaunchSwitchTests {
    @Test func theSwitchSurvivesTheLaunchStrip() {
        #expect(LaunchIdentity.inTreePagesKey == InTreePages.environmentKey)
        for value in ["1", "0"] {
            let launch = [InTreePages.environmentKey: value]
            #expect(!LaunchIdentity.inheritedKeys(processEnvironment: launch, bundledEnvironment: [:])
                .contains(InTreePages.environmentKey), "the launch strip took \(InTreePages.environmentKey)=\(value)")
            #expect(InTreePages.decide(fileOverride: nil, environment: launch).1 == "environment")
        }
    }

    /// The page resize fence's wait override (`CMUX_CEF_RESIZE_FENCE_MS`, `CEFLayerHosting.resizeFenceTimeoutOverrideMs`)
    /// reaches the app from a harness launch: the strip took it, so a harness's fence experiment ran with the override
    /// at 0 (other-Mac run on 9dfb6ffe: app.log "ignored inherited CMUX_CEF_RESIZE_FENCE_MS").
    @Test func theResizeFenceOverrideSurvivesTheLaunchStrip() {
        let launch = ["CMUX_CEF_RESIZE_FENCE_MS": "500"]
        #expect(!LaunchIdentity.inheritedKeys(processEnvironment: launch, bundledEnvironment: [:])
            .contains("CMUX_CEF_RESIZE_FENCE_MS"), "the launch strip took CMUX_CEF_RESIZE_FENCE_MS")
        let foreign = launch.merging(["CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly"]) { a, _ in a }
        #expect(LaunchIdentity.inheritedKeys(processEnvironment: foreign, bundledEnvironment: [:])
            .contains("CMUX_CEF_RESIZE_FENCE_MS"), "another cmux's override reached this app")
    }

    /// A build without dev tools (Release, RC, a Release-compiled dev build such as `in-tree-pages-release` from the Tag
    /// Opener: no Debug Settings file) runs in-tree pages by default; it once latched child-window pages unless
    /// `CMUX_IN_TREE_PAGES=1` was in its environment. It reads no Debug Settings file, so a file's Off does not reach it
    /// and only `CMUX_IN_TREE_PAGES=0` turns the mode off. A NIGHTLY has dev tools: its Debug Settings Off does.
    @Test func aBuildWithoutDebugSettingsRunsThemByDefault() throws {
        #expect(!DevTools.isAvailable(bundleID: "com.cmuxterm.app", isDebugBuild: false))
        #expect(!DevTools.isAvailable(bundleID: "com.cmuxterm.app.debug.in-tree-pages-release", isDebugBuild: false))
        #expect(DevTools.isAvailable(bundleID: "com.cmuxterm.app.nightly.cmux-next", isDebugBuild: false))
        let file = FileManager.default.temporaryDirectory.appending(path: "cn-in-tree-off-\(UUID().uuidString).json")
        try Data(#"{"version":1,"values":{"browser.inTreePages":false}}"#.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        func decided(devTools: Bool, _ environment: [String: String] = [:]) -> (Bool, String) {
            InTreePages.decide(fileOverride: InTreePages.launchFileOverride(devTools: devTools, file: file),
                               environment: environment)
        }
        let release = decided(devTools: false)
        #expect(release.0 && release.1 == "default", "a build without Debug Settings ran child-window pages (\(release.1))")
        let off = decided(devTools: false, [InTreePages.environmentKey: "0"])
        #expect(!off.0 && off.1 == "environment")
        let nightly = decided(devTools: true)
        #expect(!nightly.0 && nightly.1 == "file", "a NIGHTLY's Debug Settings Off left in-tree pages \(nightly)")
    }

    /// One that another cmux's terminal passed on is that cmux's, and goes, like every other launch switch.
    @Test func aSwitchAnotherCmuxSetGoes() {
        let foreign = [InTreePages.environmentKey: "1", "CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly"]
        #expect(LaunchIdentity.inheritedKeys(processEnvironment: foreign, bundledEnvironment: [:])
            .contains(InTreePages.environmentKey))
    }
}
