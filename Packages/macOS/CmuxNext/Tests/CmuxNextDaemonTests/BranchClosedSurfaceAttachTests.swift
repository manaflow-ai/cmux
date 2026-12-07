import Foundation
import Testing
@testable import CmuxNextDaemon

/// A view re-attached for good to a terminal the daemon had closed (Aziz's NIGHTLY, 2026-12-06): the daemon's
/// refusal was the bare text "unknown surface N", which the app could not tell from a failure that passes.
/// Against the same-tree daemon: the attach of a closed tab throws the refusal with `surface.not_found`
/// (``DaemonError/isSurfaceNotFound``), and the tab beside it still attaches.
///
/// test-category: guard why=the daemon's definite attach refusal must reach the app as its typed code
@Suite(.enabled(if: RealBinary.isBranchBuild, "needs the same-tree cmux-tui (scripts/cmux-next/pin-cmux-tui.sh fetch)"),
       .timeLimit(.minutes(2)), .liveDaemon)
struct BranchClosedSurfaceAttachTests {
    @Test func attachingAClosedTabIsRefusedAsNotFound() async throws {
        try await BranchDaemonHarness.with(daemonEnvironment: TerminalHosts.daemonEnvironment(), terminalReapGraceSeconds: 1) { h in
            let (key, pane, kept) = try await h.workspaceWithTerminal("closed-attach")
            let state = h.root.appendingPathComponent("state")
            let before = TerminalHosts.terminals(daemon: h.identity.pid, state: state)
            let created = try await h.connection.newTab(in: pane, options: SpawnOptions(cwd: h.root.path, workspace: key))
            _ = try await h.run("echo closed-$((40+2))", in: created.surface, until: "closed-42")
            let host = TerminalHosts.terminals(daemon: h.identity.pid, state: state).subtracting(before)
            let tab = try #require(try await h.tab(created.surface))
            // What the view of that tab holds: its surface, its terminal's id and the daemon's generation.
            let target = TerminalAttachment.Target(tab: tab, generation: h.identity.generation)
            try await h.connection.closeTab(created.surface)
            // The closed tab's terminal runs on for the reap grace (1 s here), then the daemon ends it.
            let leaked = await TerminalHosts.awaitExit(host)
            #expect(leaked.isEmpty, "the closed tab's terminal outlived the reap grace: \(leaked)")

            for attempt in 1...2 {
                do {
                    let attachment = try await TerminalAttachment.attach(endpoint: h.endpoint, target: target,
                                                                         size: CellSize(cols: 100, rows: 30), claimGeometry: false)
                    await attachment.detach()
                    Issue.record("attempt \(attempt): a closed tab attached")
                } catch let error as DaemonError {
                    #expect(error.isSurfaceNotFound, "attempt \(attempt): the refusal has no surface.not_found code: \(error)")
                }
            }

            // A running terminal is not refused.
            let running = try #require(try await h.tab(kept))
            let attachment = try await TerminalAttachment.attach(
                endpoint: h.endpoint, target: .init(tab: running, generation: h.identity.generation),
                size: CellSize(cols: 100, rows: 30), claimGeometry: false)
            await attachment.detach()
        }
    }
}
