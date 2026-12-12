import AppKit
@testable import CmuxNextAgentActivity
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A finished turn's notification moves its workspace to the top of the sidebar (`notifications.attention.moveToTop`,
/// on by default) and then changes that row (unread, the notification's text). The list splices a one-row move into
/// the layout it shows, but the row patch that followed the move voided the move's record, so the list laid out every
/// row and rebuilt every row cache for each finished turn: 401 rows laid out among 400 workspaces, 2,001 among 2,000
/// (`layout_rows`, `row_cache_rows`, and one layout call for each row in `ffi_calls`), once per turn of each of 200
/// streaming chats.
///
/// The list's work for one such turn end is the same among 2,000 workspaces as among 200: the moved row out and in
/// again, no row cache rebuilt. Counts (`debug.sidebar_perf`), never times.
@MainActor @Suite(.serialized)
struct NotifiedRowMoveCostTests {
    static let turns = 10

    /// The sidebar's counters over `turns` turn ends, each of another chat, among `count` workspaces, and the first
    /// rows the model lists after them.
    static func counts(_ count: Int) async throws -> (work: [String: Int], top: [String]) {
        typealias T = StreamedTurnCostTests
        return try await T.withRig(count) { rig in
            let turns = AgentTurnStateStore.shared, lanes = rig.services.agentLanes
            var work: [String: Int] = [:]
            for turn in 0..<Self.turns {
                let workspace = 20 + turn, name = T.session(workspace)
                // The chat's own end of the turn, before its notification.
                turns.apply(session: name, sessionName: "chat \(workspace)", state: .done, lastMessage: "a", muted: false, title: "chat \(workspace)",
                            detail: AgentChatDetail(model: "mock"))
                lanes.set(name, T.lane(workspace, .idle, unread: true))
                await T.settle(rig)
                _ = SidebarView.perfCounters(reset: true)
                // What the daemon sends: the notification, and the chat tab's ring.
                rig.rings[workspace] = UInt64(900 + turn)
                let notice = try T.notification(UInt64(900 + turn), workspace: workspace)
                _ = rig.store.apply(batch: [rig.envelope(.notification(notice)), rig.envelope(rig.ringDelta(workspace))])
                await T.settle(rig)
                for (name, value) in SidebarView.perfCounters(reset: true) where !name.hasSuffix("_ns") && !name.hasSuffix("_max") && !name.contains("@") {
                    work[name, default: 0] += value
                }
            }
            let top = rig.controller.sidebar.model.sections.first?.nodes.prefix(3).map { "\($0.id)" } ?? []
            return (work, top)
        }
    }

    @Test(.timeLimit(.minutes(20)))
    func aNotifiedRowMovesToTheTopAmong2000WorkspacesAsAmong200() async throws {
        let small = try await Self.counts(200)
        let large = try await Self.counts(2_000)
        // Every count, also when the test passes.
        for name in Set(small.work.keys).union(large.work.keys).sorted() {
            print("notified-move \(name) per \(Self.turns) turn ends: W=200 \(small.work[name, default: 0]), W=2000 \(large.work[name, default: 0])")
        }
        print("notified-move top rows: W=200 \(small.top), W=2000 \(large.top)")
        // The rows did move: the last notified workspace is first, the one before it second.
        let last = 20 + Self.turns - 1
        for (size, top) in [(200, small.top), (2_000, large.top)] {
            #expect(top.count >= 2 && top[0].contains(StreamedTurnCostTests.key(last)) && top[1].contains(StreamedTurnCostTests.key(last - 1)),
                    "among \(size) workspaces the notified rows are not at the top: \(top)")
        }
        // The list's own work: the layout of rows, the row caches, the reloads.
        for name in ["list_reloads", "layout_rows", "row_cache_rows", "row_patches", "row_maps", "rows_made"] {
            #expect(large.work[name, default: 0] == small.work[name, default: 0],
                    "\(Self.turns) notified turn ends: \(name) \(small.work[name, default: 0]) among 200 workspaces, \(large.work[name, default: 0]) among 2,000")
        }
        for (size, work) in [(200, small.work), (2_000, large.work)] {
            #expect(work["row_cache_rows", default: 0] == 0, "among \(size) workspaces the list rebuilt \(work["row_cache_rows", default: 0]) row caches")
            // A move is the row out and the row in.
            #expect(work["layout_rows", default: 0] <= 2 * Self.turns,
                    "among \(size) workspaces the list laid out \(work["layout_rows", default: 0]) rows for \(Self.turns) moved rows")
        }
    }
}
