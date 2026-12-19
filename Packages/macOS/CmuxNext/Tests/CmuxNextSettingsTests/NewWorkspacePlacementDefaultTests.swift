import CmuxNextSettings
import Testing

/// A new workspace goes right after the workspace the window shows by default, in its group (2026-12-09, the
/// user: Cmd-N makes the new workspace right after the focused row, not at the top of its group). The default
/// was `top` from 2026-11-12, `afterCurrent` from 2026-11-06 and `top` from 2026-10-20. The daemon's default is
/// the same (cmux-tui-util `user_settings.rs`, tied to the schema row by its own test), and the new row shows at
/// its slot from the press (`PendingWorkspaceRows`). `top` and `bottom` stay choices.
struct NewWorkspacePlacementDefaultTests {
    @Test func anEmptyConfigPlacesNewWorkspacesAfterTheCurrentOne() {
        #expect(CmuxConfigSnapshot.newWorkspacePlacementDefault == .afterCurrent)
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.newWorkspacePlacement == .afterCurrent, "an empty cmux-next.json reads with the after-current rule")
        #expect(SettingsSchema.descriptor(for: ["workspaces", "newPlacement"])?.defaultValue == .string("afterCurrent"))
    }

    /// No `workspaces.newPlacement` key is After Current, whatever else the file's `workspaces` holds.
    @Test func noKeyIsAfterCurrent() {
        let root = JSONValue.object(["workspaces": .object([:])])
        #expect(CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).newWorkspacePlacement == .afterCurrent)
    }

    @Test func aValueTheAppDoesNotKnowFallsBackToAfterCurrent() {
        let root = JSONValue.object(["workspaces": .object(["newPlacement": .string("sideways")])])
        #expect(CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).newWorkspacePlacement == .afterCurrent)
    }

    @Test(arguments: [NewWorkspacePlacement.afterCurrent, .bottom, .top])
    func everyPlacementStaysAChoice(_ placement: NewWorkspacePlacement) {
        let root = JSONValue.object(["workspaces": .object(["newPlacement": .string(placement.rawValue)])])
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(snapshot.newWorkspacePlacement == placement)
    }
}
