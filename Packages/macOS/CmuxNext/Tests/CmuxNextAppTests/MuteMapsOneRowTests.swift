import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// UNREAD MUTE (sidebar conformance lane, 2026-12-07): muting one workspace mapped every row of the window again
/// (`changed` 1, `row_maps` 32, `rows_made` 32, `rebuilds` 2, `section_sets` 1 among 30 workspaces), because the muted
/// set was an input of the sidebar's structural pass that every row took by value.
///
/// A mute or an unmute of one workspace maps that workspace's row and no other, and sets no sections: the same counts
/// (`debug.sidebar_perf`) in a window of 2,000 workspaces as in one of 200. Counts, never times.
@MainActor @Suite(.serialized)
struct MuteMapsOneRowTests {
    /// The sidebar's counters over one mute and one unmute of `target`, and what the row showed after each.
    static func counts(_ count: Int, target: Int) async throws -> (mute: [String: Int], unmute: [String: Int], shown: [Bool]) {
        try await StreamedTurnCostTests.withRig(count) { rig in
            let notifications = rig.services.notifications
            let model = rig.controller.sidebar.model
            let id = try #require(rig.store.workspaces.first { $0.key?.rawValue == StreamedTurnCostTests.key(target) }?.id, "fixture: no workspace \(target)")
            var shown: [Bool] = []
            @MainActor func step(_ write: @MainActor () -> Void) async -> [String: Int] {
                await StreamedTurnCostTests.settle(rig)
                _ = SidebarView.perfCounters(reset: true)
                write()
                await StreamedTurnCostTests.settle(rig)
                shown.append(model.workspace(CmuxNextSidebar.WorkspaceID(id))?.muted == true)
                return SidebarView.perfCounters(reset: false).filter { $0.value != 0 }
            }
            try #require(model.workspace(CmuxNextSidebar.WorkspaceID(id))?.muted == false, "fixture: workspace \(target) has no row, or a muted one")
            // What the mute action writes (`notifications.toggleWorkspaceMute`): the set with the workspace's key.
            let mute = await step { notifications.preferences.mutedWorkspaces.insert(id) }
            let unmute = await step { notifications.preferences.mutedWorkspaces.remove(id) }
            return (mute, unmute, shown)
        }
    }

    @Test(.timeLimit(.minutes(20)))
    func aMuteMapsItsOwnRowAmong2000WorkspacesAsAmong200() async throws {
        let small = try await Self.counts(200, target: 50)
        let large = try await Self.counts(2_000, target: 50)
        let counters = ["row_maps", "rows_made", "row_patches", "row_invalidations", "rebuilds", "section_sets", "rows_walked", "list_reloads", "layout_rows"]
        for (name, atSmall, atLarge) in [("mute", small.mute, large.mute), ("unmute", small.unmute, large.unmute)] {
            // Every count, also when the test passes.
            for counter in counters {
                print("mute-cost \(name) \(counter): W=200 \(atSmall[counter, default: 0]), W=2000 \(atLarge[counter, default: 0])")
            }
            for (size, at) in [(200, atSmall), (2_000, atLarge)] {
                #expect(at["row_maps", default: 0] == 1, "a \(name) of one workspace mapped \(at["row_maps", default: 0]) rows among \(size)")
                #expect(at["rows_made", default: 0] == 1, "a \(name) of one workspace made \(at["rows_made", default: 0]) rows among \(size)")
                #expect(at["rebuilds", default: 0] == 0, "a \(name) of one workspace rebuilt the sidebar \(at["rebuilds", default: 0]) times among \(size)")
                #expect(at["section_sets", default: 0] == 0, "a \(name) of one workspace set the sections \(at["section_sets", default: 0]) times among \(size)")
            }
            for counter in counters {
                #expect(atLarge[counter, default: 0] == atSmall[counter, default: 0],
                        "a \(name) of one workspace: \(counter) \(atSmall[counter, default: 0]) among 200 workspaces, \(atLarge[counter, default: 0]) among 2,000")
            }
        }
        #expect(small.shown == [true, false] && large.shown == [true, false],
                "the row did not follow the mute: \(small.shown) among 200, \(large.shown) among 2,000")
    }
}
