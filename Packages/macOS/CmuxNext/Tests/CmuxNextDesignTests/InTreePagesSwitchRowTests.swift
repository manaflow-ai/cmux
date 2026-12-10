@testable import CmuxNextDesign
import CmuxNextDesignTokens
import Testing

/// Debug Settings › Chromium In-Tree Pages › "Pages in the window's view tree" told a lie in a build tagged
/// `in-tree-pages…` (user, 34f21f2f): the switch showed Off (Default: Off) while the build tag had turned the mode on.
/// The row's default is the build's own (the environment, else On), so the switch shows the state with no file
/// override, and an override of the file still differs from it (the dot, Reset).
@MainActor @Suite(.serialized, .inTreePagesHeld) struct InTreePagesSwitchRowTests {
    @Test func aBuildShowsTheSwitchOnByDefault() {
        defer { InTreePages.shared.setForTesting(requested: nil) }
        InTreePages.shared.setForTesting(requested: nil)
        InTreePages.shared.latch(fileOverride: nil, environment: [:])
        #expect(InTreePages.shared.isRequested)
        #expect(InTreePages.shared.source == "default")
        #expect(InTreePages.tunable.descriptor.defaultValue == .bool(true), "with no override the switch's default is On")
    }

    /// The file's Off still turns the mode off, and the row's default stays the build's On.
    @Test func theFileOverrideStillDecidesAndDiffersFromTheBuildDefault() {
        defer { InTreePages.shared.setForTesting(requested: nil) }
        InTreePages.shared.setForTesting(requested: nil)
        InTreePages.shared.latch(fileOverride: false, environment: [:])
        #expect(!InTreePages.shared.isRequested)
        #expect(InTreePages.shared.source == "file")
        #expect(InTreePages.tunable.descriptor.defaultValue == .bool(true))
    }

    /// The switch is latched once at launch, so its descriptor says so: with `.live`, Debug Settings hid "Needs relaunch"
    /// and `debug.tunables` reported `applies: true` for a change the running app never took.
    @Test func theSwitchIsReadOnceAtLaunch() {
        #expect(InTreePages.tunable.descriptor.readCadence == .launch)
    }

    /// The environment decides before the file: the row's default follows it.
    @Test func theEnvironmentDecidesTheDefault() {
        defer { InTreePages.shared.setForTesting(requested: nil) }
        InTreePages.shared.setForTesting(requested: nil)
        InTreePages.shared.latch(fileOverride: true, environment: [InTreePages.environmentKey: "0"])
        #expect(!InTreePages.shared.isRequested)
        #expect(InTreePages.shared.source == "environment")
        #expect(InTreePages.tunable.descriptor.defaultValue == .bool(false))
    }
}
