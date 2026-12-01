import CmuxNextSidebar
import Foundation
import Testing

/// Leo 2026-11-27: "rfd for this would be quite good. i think we can prob do some fast-bench type things for
/// risky areas" (RFD 0225). Lawrence's NIGHTLY beachballed 2-6 s at a time (c6ff124, 1104 workspaces, a
/// ~160 KB cmux.json): each sidebar flush mapped every Chief-owned row, each row asked every Chief's picture,
/// and each picture sent the whole settings file over the Rust bridge (`welcome.mascotPicked`, cmux#59531).
///
/// This times the sidebar's full flush alone: a settings or theme change gives the `SidebarRowFeed` new
/// inputs, so every one of the 1104 rows maps again through `SidebarLaneStatus.applying` with the
/// `chiefAvatar` SidebarBridge passes (`SidebarChiefFixture`: five Chiefs owning every chat, the ~160 KB
/// settings file, each picture from `ChiefPetSettingsRows.chosenPicture` with the real file root).
/// SidebarChiefLagTests budgets the ticking frames around it; this budgets the one pass that remaps them all.
/// It prints `SIDEBAR-CHIEF-FLUSH` and fails when the worst measured pass is over 250 ms of main-thread CPU.
/// `cmux-next-sidebar-bench.yml` runs it on pull requests that touch the sidebar, Chief or Home rule paths.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)))
struct ChiefFaceFlushBenchTests {
    static let workspaces = 1104
    /// One full flush on the main actor at 1104 rows: a few frames, never a beachball.
    static let budgetMs = 250.0
    /// Passes after the first, which warms caches.
    static let measuredPasses = 3

    @Test func fullSidebarFlushWithChiefsAndABigConfigStaysUnderBudget() async throws {
        let fixture = try await SidebarChiefFixture.make(workspaces: Self.workspaces)
        defer { fixture.tearDown() }
        #expect(fixture.configBytes > 150_000, "the bench needs Lawrence's settings size (\(fixture.configBytes) bytes)")
        #expect(fixture.lanes.chiefParticipants.count == SidebarChiefFixture.chiefs.count, "every Chief owns its children")
        #expect(fixture.ids.count == Self.workspaces, "the feed mapped \(fixture.ids.count) rows")

        var passes: [Double] = []
        for pass in 0...Self.measuredPasses {
            fixture.resetCounts()
            let start = SidebarLagBench.threadCPU()
            fixture.remap()
            let ms = (SidebarLagBench.threadCPU() - start) * 1_000
            #expect(fixture.avatarCalls >= Self.workspaces, "pass \(pass): every Chief-owned row asks its avatar (\(fixture.avatarCalls))")
            if pass > 0 { passes.append(ms) }
        }
        #expect(fixture.mapped.values.contains { $0.chiefAvatar != nil }, "no mapped row has a Chief avatar")

        let worst = passes.max() ?? 0, best = passes.min() ?? 0
        print(String(format: "SIDEBAR-CHIEF-FLUSH workspaces=%d chiefs=%d config_bytes=%d best_ms=%.1f worst_ms=%.1f passes_ms=%@ budget_ms=%.0f",
                     Self.workspaces, SidebarChiefFixture.chiefs.count, fixture.configBytes, best, worst,
                     passes.map { String(format: "%.1f", $0) }.joined(separator: ","), Self.budgetMs))
        #expect(worst < Self.budgetMs, "one sidebar flush at \(Self.workspaces) Chief rows took \(Int(worst)) ms on the main actor (budget \(Int(Self.budgetMs)))")
    }
}
