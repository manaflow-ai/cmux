import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import CmuxNextCompat
import CmuxNextHibernation
import Foundation
import Testing

/// The warm-up's signals that are not a pointer rest on a row (plans/cmux-next/workspace-prewarm-DESIGN.md, "More
/// signals"), on a real window of a large session: a keyboard run through workspaces attaches nothing until the shown
/// one rests, then its neighbors attach ahead; a held modifier warms its digit targets once per hold; a tab asking for
/// attention and a sidebar tab row attach ahead, a tab with a surface never; guesses that keep missing stop
/// premounting views until one is opened; the app's own footprint and heat shrink the budget.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspacePrewarmSignalsTests {
    private static let roomy = WorkspacePrewarmBudget(mounts: 2, contents: 4, neighborRadius: 1, attaches: 6)

    private static func workspace(_ number: Int, in store: DaemonStore) throws -> WorkspaceModel {
        let key = WorkspaceKey(rawValue: LargeSessionWindowFixture.key(number))
        return try #require(store.workspaces.first { $0.key == key }, "fixture: no workspace \(number)")
    }

    private static func terminal(of workspace: WorkspaceModel) throws -> String {
        try #require(workspace.screens.flatMap(\.panes).flatMap(\.tabs).first { $0.kind == .pty }?.id, "fixture: no terminal in \(workspace.id)")
    }

    /// Waits past the dwell for the gates' hop (test only: the app never waits on them).
    private static func pastTheDwell() async throws {
        try await Task.sleep(for: HoverWakeIntent.dwell * 3)
        await LargeSessionWindowFixture.drainMain()
    }

    private static func until(_ what: String, seconds: Double = 5, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline {
            await LargeSessionWindowFixture.drainMain()
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "\(what) never happened")
    }

    @Test func aKeyRunThroughWorkspacesAttachesNothingUntilTheShownOneRests() async throws {
        try await LargeSessionWindowFixture.withController(.large) { store, controller in
            controller.prewarm.budgetOverride = Self.roomy
            try await Self.pastTheDwell() // the fixture's own first show rests and may count once
            let before = controller.prewarm.counts["step"] ?? 0
            for number in 3...8 { // one turn: a held Next Workspace key
                controller.services.windows.show(workspaceID: try Self.workspace(number, in: store).id, in: controller.state, from: .thisWindow)
            }
            #expect((controller.prewarm.counts["step"] ?? 0) == before, "a run attached ahead before it rested: \(controller.prewarm.counts)")
            try await Self.pastTheDwell()
            #expect(controller.prewarm.counts["step"] == before + 1, "the rested workspace's neighbors did not attach ahead once: \(controller.prewarm.counts)")
            #expect(!controller.services.cache.attachAhead.keys.isEmpty, "no terminal attached ahead")
        }
    }

    /// Next Workspace twice, then a rest: the row one further the same way gets a premounted view, and the next step
    /// shows that view (no cold build, no panes filling in one by one).
    @Test func aRestAfterAStepPremountsTheRowAheadAndTheNextStepTakesIt() async throws {
        try await LargeSessionWindowFixture.withController(.large) { _, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let order = controller.prewarmHooks.order()
            try #require(order.count > 12, "fixture: too few rows")
            let shown = controller.state.workspaceID
            let start = try #require((4..<(order.count - 3)).first { ![order[$0 - 1], order[$0], order[$0 + 1]].contains(shown) }, "fixture: no free run")
            controller.services.windows.show(workspaceID: order[start - 1], in: controller.state, from: .thisWindow)
            controller.services.windows.show(workspaceID: order[start], in: controller.state, from: .thisWindow) // one step down
            try await Self.until("the row ahead is premounted") { controller.prewarm.views[order[start + 1]] != nil }
            #expect(controller.prewarm.views[order[start - 1]] == nil, "the row the step came from was premounted")
            #expect(controller.prewarm.counts["stepAhead"] == 1, "\(controller.prewarm.counts)")

            controller.services.windows.show(workspaceID: order[start + 1], in: controller.state, from: .thisWindow) // the next step
            await LargeSessionWindowFixture.drainMain()
            #expect(controller.prewarm.shownPrewarmed.last == order[start + 1], "the next step built a new view instead of the premounted one")
            #expect(controller.prewarm.accuracy.misses == 0)
        }
    }

    @Test func guessesThatKeepMissingStopMountingUntilOneIsOpened() async throws {
        try await LargeSessionWindowFixture.withController(.large) { store, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let rows = try (3...(3 + WorkspacePrewarmAccuracy.missRun)).map { try Self.workspace($0, in: store).id }
            for row in rows.prefix(WorkspacePrewarmAccuracy.missRun) {
                controller.prewarm.intent(row, cause: "row")
                try await Self.until("row \(row) is premounted") { controller.prewarm.views[row] != nil }
            }
            controller.prewarm.graceEnded(at: .now + WorkspacePrewarmBudget.grace + .seconds(1)) // none was opened
            #expect(!controller.prewarm.accuracy.mounts, "\(WorkspacePrewarmAccuracy.missRun) misses in a row left mounts on")

            let last = try #require(rows.last)
            controller.prewarm.intent(last, cause: "row")
            try await Self.pastTheDwell()
            #expect(controller.prewarm.views.isEmpty, "a rest premounted a view while the guesses kept missing")

            controller.services.windows.show(workspaceID: last, in: controller.state, from: .thisWindow) // the guess came true
            await LargeSessionWindowFixture.drainMain()
            #expect(controller.prewarm.accuracy.mounts, "a hit did not turn mounts back on")
            controller.prewarm.intent(rows[0], cause: "row")
            try await Self.until("a rest premounts again after the hit") { controller.prewarm.views[rows[0]] != nil }
        }
    }

    @Test func aHeldModifierWarmsItsDigitTargetsOncePerHold() async throws {
        try await LargeSessionWindowFixture.withController(.large) { _, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let hints = try #require(controller.shortcutHints)
            let sidebar = controller.sidebar.container.sidebarView
            for _ in 0..<300 where !hints.hints(held: [.command]).contains(where: { $0.target?.hasPrefix("workspace:") == true }) { // rows laid out
                sidebar.layoutSubtreeIfNeeded()
                sidebar.list.reload(animated: false)
                await LargeSessionWindowFixture.drainMain()
            }
            hints.debugShow([.command])
            try #require(hints.shownHints.contains { $0.target?.hasPrefix("workspace:") == true }, "fixture: a Command hold shows no workspace chip")
            #expect(controller.prewarm.counts["hold"] == 1, "a hold did not warm its digit targets: \(controller.prewarm.counts)")
            hints.refresh() // a scroll or focus move re-places the chips of the same hold
            #expect(controller.prewarm.counts["hold"] == 1, "one hold warmed twice")
        }
    }

    @Test func attentionAndSidebarTabRowsAttachAheadButNeverATabWithASurface() async throws {
        try await LargeSessionWindowFixture.withController(.large) { store, controller in
            controller.prewarm.budgetOverride = Self.roomy
            let asking = try Self.terminal(of: Self.workspace(5, in: store))
            controller.prewarm.attention(asking)
            #expect(controller.prewarm.counts["attention"] == 1 && controller.services.cache.attachAhead.keys.contains(asking),
                    "a tab asking for attention did not attach ahead: \(controller.prewarm.counts)")

            let row = try Self.terminal(of: Self.workspace(6, in: store))
            controller.prewarm.noteSidebarTab(row)
            try await Self.pastTheDwell()
            #expect(controller.prewarm.counts["sidebarTab"] == 1 && controller.services.cache.attachAhead.keys.contains(row),
                    "a rest on a sidebar tab row did not attach ahead: \(controller.prewarm.counts)")

            let shown = try #require(controller.services.cache.terminals.keys.first, "fixture: no terminal surface shows")
            controller.prewarm.attention(shown)
            #expect(controller.prewarm.counts["attention"] == 1, "a tab with a surface attached ahead")

            // Nobody opened the asking tab through its grace: it goes, and its next notifications replay nothing for the cooldown.
            let graceEnd = ContinuousClock.now + WorkspacePrewarmBudget.grace + .seconds(1)
            controller.prewarm.graceEnded(at: graceEnd)
            #expect(!controller.services.cache.attachAhead.keys.contains(asking), "the unopened attention attachment outlived its grace")
            controller.prewarm.attention(asking, now: graceEnd)
            #expect(controller.prewarm.counts["attention"] == 1, "an unopened tab attached again for attention within the cooldown")
            controller.prewarm.attention(asking, now: graceEnd + WorkspacePrewarmer<NSView>.attentionCooldown)
            #expect(controller.prewarm.counts["attention"] == 2, "the cooldown never ended: \(controller.prewarm.counts)")
        }
    }

    @Test func theAppsOwnFootprintAndHeatShrinkTheBudget() {
        let physical: UInt64 = 16 << 30
        let full = WorkspacePrewarmBudget(pressure: .normal, lowPower: false, physicalBytes: physical)
        #expect(full.limited(footprintBytes: 1 << 30, physicalBytes: physical, thermal: .nominal) == full)
        #expect(full.limited(footprintBytes: physical / 4, physicalBytes: physical, thermal: .nominal).mounts == 0, "a quarter of memory still premounts")
        #expect(full.limited(footprintBytes: physical / 3, physicalBytes: physical, thermal: .nominal) == .none, "a third of memory still warms")
        #expect(full.limited(footprintBytes: 0, physicalBytes: physical, thermal: .serious).neighborRadius == 0)
        #expect(full.limited(footprintBytes: 0, physicalBytes: physical, thermal: .critical) == .none)
    }
}
