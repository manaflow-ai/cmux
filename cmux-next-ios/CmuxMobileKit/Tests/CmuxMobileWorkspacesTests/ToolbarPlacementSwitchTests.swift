#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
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

    /// The catalog entry (Settings > Developer > Switches, `cmux-dev://switch`, `switch.sh`) names the
    /// key WorkspaceScreen reads and every placement, with DEV builds' default.
    @Test func catalogMatchesTheWorkspaceReader() throws {
        let entry = try #require(DevSwitches.named("shell.toolbarPlacement"))
        #expect(entry.key == CmuxMobilePreferences.Key.toolbarPlacement)
        #expect(Set(entry.options.map(\.value)) == Set(WorkspaceToolbarPlacement.allCases.map(\.rawValue)))
        #expect(entry.options.count == WorkspaceToolbarPlacement.allCases.count)
        #expect(entry.defaultValue == "top")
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
