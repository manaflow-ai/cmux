@testable import RemoteLayerSample
import Testing

/// One sample process serves every pane: its launch flags reach only the pane it was launched for.
@Suite struct SamplePaneFlagsTests {
    let launched = ["cmux-remote-layer-sample", "--glass", "--opaque-canvas"]

    @Test func theLaunchFlagsApplyToTheFirstPane() {
        let flags = SamplePaneFlags(pane: 1, open: [], launched: launched)
        #expect(flags.has("--glass"))
        #expect(flags.has("--opaque-canvas"))
    }

    @Test func aLaterPaneWithNoArgumentsGetsNone() {
        let flags = SamplePaneFlags(pane: 2, open: [], launched: launched)
        #expect(!flags.has("--glass"))
        #expect(!flags.has("--opaque-canvas"))
    }

    @Test func aLaterPaneHonorsItsOwnFlagsOnly() {
        let flags = SamplePaneFlags(pane: 3, open: ["--glass"], launched: launched)
        #expect(flags.has("--glass"))
        #expect(!flags.has("--opaque-canvas"))
    }
}
