import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A full-history load's state in the find bar, and loads whose seed waits for the
/// pane's surface to reach tmux's grid.
@MainActor
@Suite struct RemoteTmuxFullHistoryLoadStateTests: RemoteTmuxFullHistorySeedTesting {
    // MARK: - The find bar's load state

    @Test(.timeLimit(.minutes(1))) func aPanesLoadOutlivesARebuiltFindBarAndEndsAtTheNextSeed() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let held = mirrorHoldingPane7(fixture)
        let sessionMirror = held.mirror
        defer { held.close() }

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        let load = Task { await search.load() }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        // A find bar rebuilt mid-load (a portal reparent) shows the same load and its spinner.
        #expect(sessionMirror.fullHistorySearch(forPane: 7) === search)
        #expect(search.state == .loading)
        // The load's own seed reaches the mirror before the load finishes, and must not end it.
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])
        #expect(await load.value)
        #expect(search.state == .loaded(historyRows: 2, truncated: false))

        // A visible-screen repaint leaves the scrollback alone.
        sessionMirror.routeSeed(paneId: 7, seed: Self.seed(.visibleRepaint))
        #expect(search.state == .loaded(historyRows: 2, truncated: false))
        // A reconnect reseed replaces the scrollback with the newest rows again.
        sessionMirror.routeSeed(paneId: 7, seed: Self.seed(.fullHistory))
        #expect(search.state == .notLoaded)
    }

    @Test(.timeLimit(.minutes(1))) func aReseedPaintedAfterTheLoadsRowsLeavesTheHistoryNotLoaded() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let held = mirrorHoldingPane7(fixture)
        let sessionMirror = held.mirror
        defer { held.close() }

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        let load = Task { await search.load() }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])
        // The surface shows pane 7's grid, so the load's rows painted straight away.
        #expect(sessionMirror.pendingPaneSeedBytes[7] == nil)

        // Before the load resumes, a reconnect reseed paints only the newest rows over them.
        sessionMirror.routeSeed(paneId: 7, seed: Self.seed(.fullHistory))

        #expect(await load.value == false)
        #expect(search.state == .notLoaded)
    }

    @Test(.timeLimit(.minutes(1))) func aReseedPaintedAfterTheLoadsRowsRunsTheSearchOverItsRows() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let held = mirrorHoldingPane7(fixture)
        let sessionMirror = held.mirror
        defer { held.close() }

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        // Each rerun notes whether the reconnect's rows were on the surface when it ran.
        var replacementPainted = false
        var reruns: [Bool] = []
        search.rerunSearch = { reruns.append(replacementPainted) }
        let load = Task { await search.load() }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])
        sessionMirror.routeSeed(paneId: 7, seed: Self.seed(.fullHistory))
        replacementPainted = true

        #expect(await load.value == false)
        // The open search covered the load's rows, which are gone, so it runs once more
        // over the rows the reconnect painted.
        #expect(reruns == [true])
    }

    @Test(.timeLimit(.minutes(1))) func aReseedPaintedBeforeTheLoadsRowsLeavesTheLoadLoaded() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let held = mirrorHoldingPane7(fixture)
        let sessionMirror = held.mirror
        defer { held.close() }

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        let load = Task { await search.load() }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        // A reconnect reseed paints while the load's queue is still in tmux; the load's
        // rows paint after it and replace its scrollback.
        sessionMirror.routeSeed(paneId: 7, seed: Self.seed(.fullHistory))
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])

        #expect(await load.value)
        #expect(search.state == .loaded(historyRows: 2, truncated: false))
    }

    @Test(.timeLimit(.minutes(1))) func aLoadForAPaneNoWindowShowsFails() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = try #require(manager.selectedWorkspace)
        let sessionMirror = RemoteTmuxSessionMirror(
            host: fixture.connection.host,
            sessionName: "work",
            connection: fixture.connection,
            tabManager: manager,
            workspace: workspace
        )
        defer {
            sessionMirror.detachObserver()
            withExtendedLifetime((manager, workspace)) {}
        }
        // No window holds pane 7, so the mirror has no surface to paint the rows on.
        #expect(fixture.connection.pendingCommandKindsForTesting.isEmpty)

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        let load = Task { await search.load() }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])

        #expect(await load.value == false)
        #expect(search.state == .failed)
    }

    // MARK: - A seed that waits for the surface's grid

    @Test(.timeLimit(.minutes(1))) func aLoadWhoseRowsOverflowAnUnstartedSurfacesBufferFails() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let held = mirrorHoldingPane7(fixture)
        let sessionMirror = held.mirror
        defer { held.close() }
        // Pane 7's terminal runtime isn't live, so its surface buffers output and keeps
        // only the newest 4 MiB.
        let surface = try #require(sessionMirror.windowMirrorByWindowId[1]?.surface(forPane: 7))
        surface.releaseSurfaceForTesting()
        // With no grid from tmux for the pane, the mirror paints the seed at once.
        fixture.connection.windowsByID[1] = nil

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        let load = Task { await search.load() }
        // 40 chunks of 1,638 rows at 80 columns: about 5.4 MB of history.
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "65520 80 0", sampleRow: "sample")
        let chunk = Array(repeating: String(repeating: "x", count: 80), count: 1_638)
        replyToSeedQueue(fixture, history: Array(repeating: chunk, count: 40))

        #expect(await load.value == false)
        #expect(search.state == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func aLoadWhoseSeedIsDroppedBeforeItPaintsFails() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let held = mirrorHoldingPane7(fixture)
        let sessionMirror = held.mirror
        defer { held.close() }
        // tmux publishes a grid larger than the surface has applied, so the load's seed
        // waits in the mirror instead of painting.
        publishLaggingGrid(on: fixture.connection)

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        let load = Task { await search.load() }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])
        let deadlineID = try #require(sessionMirror.pendingPaneSeedDeadlineIDs[7])

        // The surface never reached the grid, so the mirror drops the seed and asks for
        // a plain reseed. The history never reached the terminal.
        sessionMirror.expirePendingPaneSeedDelivery(paneId: 7, deadlineID: deadlineID)

        #expect(await load.value == false)
        #expect(search.state == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func aLoadWhoseSeedWaitsForTheGridEndsWhenItPaints() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let held = mirrorHoldingPane7(fixture)
        let sessionMirror = held.mirror
        defer { held.close() }
        publishLaggingGrid(on: fixture.connection)

        let search = sessionMirror.fullHistorySearch(forPane: 7)
        let load = Task { await search.load() }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])
        #expect(sessionMirror.pendingPaneSeedBytes[7] != nil)

        // tmux goes back to the grid the surface already shows, and the waiting seed paints.
        fixture.connection.windowsByID[1] = Self.window(columns: 80, rows: 24)
        sessionMirror.reconcilePendingPaneSeedDeliveries(keeping: [7])
        #expect(sessionMirror.pendingPaneSeedBytes[7] == nil)

        #expect(await load.value)
        #expect(search.state == .loaded(historyRows: 2, truncated: false))
    }
}
