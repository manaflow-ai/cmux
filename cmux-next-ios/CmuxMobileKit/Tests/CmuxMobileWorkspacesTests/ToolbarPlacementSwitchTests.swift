#if os(iOS)
import CmuxMobileDesign
import CmuxMobileWorkspaces
import CmuxTabsKit
import Testing

/// `shell.toolbarPlacement`: the key WorkspaceScreen reads, what each value asks of TabsKit, and an
/// unknown value falls back to the build's default.
@Suite struct ToolbarPlacementSwitchTests {
    /// DEV builds start with one toolbar at the top; release builds keep the bottom thumb row until it is picked.
    @Test func defaultIsTopInDevBuilds() {
        #if DEBUG
        #expect(CmuxMobilePreferences.defaultToolbarPlacement == "top")
        #else
        #expect(CmuxMobilePreferences.defaultToolbarPlacement == "bottom")
        #endif
        #expect(CmuxMobilePreferences.Key.toolbarPlacement == "devswitch.shell.toolbarPlacement")
    }

    @Test func eachValueMovesTheControlsToItsEdge() {
        #expect(WorkspaceToolbarPlacement.named("top").controlsEdge == .top)
        #expect(WorkspaceToolbarPlacement.named("bottom").controlsEdge == .bottom)
        let fallback = WorkspaceToolbarPlacement(rawValue: CmuxMobilePreferences.defaultToolbarPlacement)
        #expect(WorkspaceToolbarPlacement.named("sideways") == fallback)
        #expect(WorkspaceToolbarPlacement.named(nil) == fallback)
    }
}
#endif
