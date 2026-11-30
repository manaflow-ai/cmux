import AppKit
import CmuxNextActions
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
@testable import CmuxNextSidebar
import Foundation
import Testing

/// cmux#66274: "i did a cmd shift T to recover a workspace but for some reason it reanimated my whole sidebar instead
/// of just repopping up the workspace in the right spot ... everything go blank before putting it in". The daemon makes
/// a reopened workspace live first (last, or at the new-row slot) and gives it its old place only in the reopen's
/// commit; the sidebar drew it at the first slot, `reveal` selected it, and the commit's move then carried the selected
/// row across the list, hiding every row it crossed. Every layout the list applies must show the reopened row only at
/// its old place, every other row in its order, and the other rows keep their views.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ReopenRowSlotTests {
    @Test func cmdShiftTDrawsTheReopenedRowOnlyAtItsOldPlace() async throws {
        let launched = try await RapidWorkspaceCreateTests.launch(sessionEvents: true)
        let services = launched.services
        let window = try #require(services.windows.active?.state.id)
        let controller = try #require(services.windows.controller(for: window))
        let list = controller.sidebar.container.sidebarView.list
        let store = services.daemon.store
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { services.sidebarDoc.store?.shown != nil }
        try #require(services.sidebarDoc.store?.shown != nil, "the same-tree daemon serves the sidebar document")
        func rows(_ layout: SidebarLayout) -> [String] {
            layout.rows.compactMap { if case let .workspace(id) = $0.key { id.rawValue } else { nil } }
        }
        func settled(_ count: Int) -> Bool {
            services.windows.registry.members(of: window).count >= count && PendingWorkspaceRows.shared.rows(in: window).isEmpty
                && rows(list.displayed).count >= count && PendingWorkspaceRows.shared.reopens.holds.isEmpty
        }
        // Four rows at least, so the closed one has rows above and below it.
        let start = services.windows.registry.members(of: window).count
        for count in (start + 1)...(start + 3) {
            _ = services.registry.perform("newTab")
            await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { settled(count) }
        }
        let before = rows(list.displayed)
        guard before.count >= 4 else { await launched.stop(); Issue.record("rows before the close: \(before)"); return }
        // Neither the first nor the last row, and not the selected one: the reopen's move crossed rows on both sides.
        let selected = controller.state.workspaceID
        let index = try #require((1..<(before.count - 1)).first { before[$0] != selected }, "rows \(before), selected \(selected ?? "-")")
        let closed = before[index]
        let seen = Set(store.closedItems.map(\.id))
        WorkspaceClose.close([store.workspace(id: closed)].compactMap { $0.map { ($0, services.daemon) } })
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) {
            !rows(list.displayed).contains(closed) && store.closedItems.contains { !seen.contains($0.id) }
        }
        let kept = rows(list.displayed)
        try #require(kept == before.filter { $0 != closed }, "rows \(before) became \(kept) after closing \(closed)")
        let views = Dictionary(uniqueKeysWithValues: kept.compactMap { id in
            list.rowViews[.workspace(WorkspaceID(id))].map { (id, ObjectIdentifier($0)) }
        })

        var frames: [[String]] = []
        list.onApply = { frames.append(rows($0)) }
        var ran = false
        let work = services.registry.capturingWork { ran = services.registry.perform("reopenClosedBrowserPanel", invocation: ActionInvocation(origin: .cli)) }
        try #require(ran, "Cmd-Shift-T did not run")
        for task in work { if let failure = await task.value { Issue.record("reopen: \(failure.message)") } }
        await RapidWorkspaceCreateTests.wait(within: .seconds(30)) { settled(before.count) && rows(list.displayed).count == before.count }
        list.onApply = nil
        let after = rows(list.displayed)
        let reopenedViews = Dictionary(uniqueKeysWithValues: kept.compactMap { id in
            list.rowViews[.workspace(WorkspaceID(id))].map { (id, ObjectIdentifier($0)) }
        })
        await launched.stop()

        let reopened = try #require(after.first { !kept.contains($0) }, "the reopened row: \(after)")
        #expect(after == Array(kept[..<index]) + [reopened] + kept[index...], "rows \(kept) became \(after), not back at \(index)")
        let elsewhere = frames.filter { $0.contains(reopened) && $0.firstIndex(of: reopened) != index }
        #expect(elsewhere.isEmpty, "frames that drew the reopened row away from its old place \(index): \(elsewhere)")
        let reordered = frames.filter { frame in frame.filter { $0 != reopened } != kept }
        #expect(reordered.isEmpty, "frames that moved the other rows: \(reordered)")
        let remade = views.filter { reopenedViews[$0.key] != $0.value }.map(\.key)
        #expect(remade.isEmpty, "rows that took a new view on the reopen: \(remade)")
    }
}
