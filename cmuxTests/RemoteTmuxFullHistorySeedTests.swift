import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Loading a mirrored pane's whole tmux history into its surface, so the
/// surface's own find (and copy-mode `/`, `n`, `N`) can reach rows older than
/// the attach seed.
@MainActor
@Suite struct RemoteTmuxFullHistorySeedTests {
    // MARK: - Reseed over the control stream

    @Test(.timeLimit(.minutes(1))) func fullHistoryReseedPaintsEveryHistoryRowBeforeTheScreen() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }

        var seeds: [RemoteTmuxPaneSeed] = []
        let token = fixture.connection.addObserver(onPaneSeed: { paneID, seed in
            if paneID == 7 { seeds.append(seed) }
            if let deliveryID = seed.deliveryID {
                fixture.connection.settlePaneSeedDelivery(deliveryID, painted: true)
            }
        })
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        let sent = try await answerQueriesUntilTheSeedQueue(fixture, shape: "1000 200 0", sampleRow: "sample")
        #expect(sent.shape.contains("display-message -p -t %7"))
        #expect(sent.shape.contains("#{history_size}"))
        let queue = sent.queue
        // One tmux command queue: pane output stays paused across every capture.
        #expect(queue.components(separatedBy: "\n").filter { !$0.isEmpty }.count == 1)
        let pause = try #require(queue.range(of: "refresh-client -A \"%7:pause\""))
        // 655 rows fit a chunk at 200 columns. The oldest chunk plans 19 rows and starts a
        // whole chunk above its end, for rows that scroll into history before tmux runs it.
        let oldest = try #require(queue.range(of: "capture-pane -p -e -S -1636 -E -982 -t %7"))
        let middle = try #require(queue.range(of: "capture-pane -p -e -S -981 -E -327 -t %7"))
        let newest = try #require(queue.range(of: "capture-pane -p -e -S -326 -E -1 -t %7"))
        let screen = try #require(queue.range(of: "capture-pane -p -e -t %7"))
        let resume = try #require(queue.range(of: "refresh-client -A \"%7:continue\""))
        #expect(pause.lowerBound < oldest.lowerBound)
        #expect(oldest.lowerBound < middle.lowerBound)
        #expect(middle.lowerBound < newest.lowerBound)
        #expect(newest.lowerBound < screen.lowerBound)
        #expect(screen.lowerBound < resume.lowerBound)

        var number = 41
        var historyChunk = 0
        for kind in fixture.connection.pendingCommandKindsForTesting {
            let lines: [String]
            switch kind {
            case .paneAltScreen:
                lines = ["0"]
            case .capturePaneHistory:
                historyChunk += 1
                lines = ["history-\(historyChunk)-a", "history-\(historyChunk)-b"]
            case .capturePane:
                lines = ["screen-top", "screen-prompt"]
            case .paneState:
                lines = [Self.paneStateLine(cursorX: 13, cursorY: 1)]
            default:
                lines = []
            }
            fixture.reply(number: number, lines: lines)
            number += 1
        }

        let outcome = await reseed.value
        // The outcome counts the rows painted, here the two the stub sent per chunk.
        #expect(outcome == .loaded(historyRows: 6, truncated: false))
        #expect(historyChunk == 3)
        let seed = try #require(seeds.last)
        #expect(seed.kind == .fullHistory)
        let painted = String(decoding: seed.snapshot, as: UTF8.self)
        // The local scrollback is cleared first, then history and screen are
        // written as one run of rows so the history scrolls into scrollback.
        #expect(painted.hasPrefix("\u{1b}[H\u{1b}[2J\u{1b}[3J"))
        let rows = try #require(painted.components(separatedBy: "\u{1b}[H\u{1b}[2J").last)
        #expect(rows == [
            "history-1-a", "history-1-b", "history-2-a", "history-2-b",
            "history-3-a", "history-3-b", "screen-top", "screen-prompt",
        ].joined(separator: "\r\n"))
    }

    @Test(.timeLimit(.minutes(1))) func aPaneOnTheAlternateScreenIsNotCaptured() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        try await waitForPendingCommands(on: fixture.connection) { !$0.isEmpty }
        _ = fixture.pipe.fileHandleForReading.availableData
        fixture.reply(number: 40, lines: ["0 80 1"])

        #expect(await reseed.value == .alternateScreen)
        #expect(fixture.connection.pendingCommandKindsForTesting.isEmpty)
        #expect(fixture.connection.pendingPaneSeeds.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aStreamResetEndsThePendingReseed() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        let sent = try await answerQueriesUntilTheSeedQueue(fixture, shape: "120 80 0", sampleRow: "sample")
        #expect(sent.queue.contains("capture-pane -p -e -S -1638 -E -1 -t %7"))

        fixture.connection.beginReconnecting()

        #expect(await reseed.value == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func historyThatOutgrewTheOldestChunkMarksTheLoadTruncated() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let token = paintingEverySeed(fixture)
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        let sent = try await answerQueriesUntilTheSeedQueue(fixture, shape: "120 80 0", sampleRow: "sample")
        // 1,638 rows fit a chunk at 80 columns; the plan holds 120 of them.
        #expect(sent.queue.contains("capture-pane -p -e -S -1638 -E -1 -t %7"))
        // More than 1,500 rows scrolled into history before tmux ran the queue, so the
        // chunk came back full and older rows may sit above it.
        replyToSeedQueue(fixture, history: [(1...1_638).map { "row-\($0)" }])

        #expect(await reseed.value == .loaded(historyRows: 1_638, truncated: true))
    }

    @Test(.timeLimit(.minutes(1))) func aLoadNobodyPaintsFails() async throws {
        // No mirror is listening, so the rows reach no terminal.
        let fixture = attachedConnection()
        defer { fixture.close() }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]])

        #expect(await reseed.value == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func historyOverTheByteBudgetKeepsTheNewestRows() async throws {
        // Each history row here is 10 bytes with its CR LF; a 40-byte budget holds four.
        let fixture = attachedConnection(fullHistoryByteBudget: 40)
        defer { fixture.close() }

        var seeds: [RemoteTmuxPaneSeed] = []
        let token = fixture.connection.addObserver(onPaneSeed: { paneID, seed in
            if paneID == 7 { seeds.append(seed) }
            if let deliveryID = seed.deliveryID {
                fixture.connection.settlePaneSeedDelivery(deliveryID, painted: true)
            }
        })
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        // The sampled rows take 3 bytes each, so the load asks for the newest 13 of the 40.
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 6000 0", sampleRow: "s")
        // Older rows can be denser than the sample. These take 10 bytes each, and the seed
        // keeps the newest four that fit.
        replyToSeedQueue(fixture, history: [(1...6).map { String(format: "row-%04d", $0) }])

        #expect(await reseed.value == .loaded(historyRows: 4, truncated: true))
        let painted = String(decoding: try #require(seeds.last).snapshot, as: UTF8.self)
        let rows = try #require(painted.components(separatedBy: "\u{1b}[H\u{1b}[2J").last)
        #expect(rows == ["row-0003", "row-0004", "row-0005", "row-0006", "screen"].joined(separator: "\r\n"))
    }

    @Test(.timeLimit(.minutes(1))) func aHistoryChunkThatCannotBeHeldFailsTheLoad() async throws {
        // 64 bytes holds the clears and the screen but not this history chunk.
        let fixture = attachedConnection(pendingPaneSeedByteLimit: 64)
        defer { fixture.close() }
        // Painting every seed, so a load that kept the chunk anyway would end loaded.
        let token = paintingEverySeed(fixture)
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "20 80 0", sampleRow: "sample")
        replyToSeedQueue(fixture, history: [(1...20).map { String(format: "history-row-%04d", $0) }])

        // Painting the screen without those rows would leave a hole the find bar
        // calls a complete load.
        #expect(await reseed.value == .failed)
    }

    // MARK: - A command in the queue that fails

    @Test(.timeLimit(.minutes(1))) func everyCommandInTheLoadsQueueTargetsThePausedPane() async throws {
        // tmux runs a line up to its first failing command and skips the rest, the closing
        // `continue` too (measured on tmux 3.7b). A command here fails only when its target
        // is gone, so while every command targets the paused pane, a skipped `continue`
        // has no pane left to resume. A command aimed at another pane could fail while
        // this one lives and leave its output paused for this client.
        let fixture = attachedConnection()
        defer { fixture.close() }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        let sent = try await answerQueriesUntilTheSeedQueue(fixture, shape: "4000 80 0", sampleRow: "sample")
        let commands = sent.queue.trimmingCharacters(in: .newlines).components(separatedBy: " ; ")
        #expect(commands.count == fixture.connection.pendingCommandKindsForTesting.count)
        for command in commands {
            #expect(
                command.hasSuffix(" -t %7") || command.contains(" -t %7 ") || command.contains("\"%7:"),
                "\(command) does not target pane 7"
            )
        }

        fixture.connection.beginReconnecting()
        #expect(await reseed.value == .failed)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "alternate screen", "oldest history chunk", "newest history chunk", "screen", "state",
    ])
    func aPaneKilledDuringTheLoadFailsItAndKeepsTheConnection(failingCommand: String) async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let token = paintingEverySeed(fixture)
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "4000 80 0", sampleRow: "sample")
        let kinds = fixture.connection.pendingCommandKindsForTesting
        let failing = try #require(Self.position(of: failingCommand, in: kinds))
        // The pane closed before tmux reached this command. tmux answers it with an error
        // and skips the rest of the line, `continue` included.
        replyToSeedQueue(fixture, history: [["row"], ["row"], ["row"]], failing: (failing, "can't find pane: %7"))

        #expect(await reseed.value == .failed)
        // The pane is gone, so nothing is left paused and the other panes keep their client.
        #expect(fixture.connection.connectionState == .connected)
        #expect(fixture.connection.pendingPaneSeeds[7] == nil)
        // No slot waits on a reply tmux will not send, so the next reply reaches its command.
        let waiting = fixture.connection.pendingCommandKindsForTesting
        #expect(!waiting.contains { Self.isPane7SeedCommand($0) }, "still waiting on \(waiting)")
    }

    @Test(.timeLimit(.minutes(1))) func aCaptureThatFailsWhileThePaneLivesReplacesTheClient() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let token = paintingEverySeed(fixture)
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "4000 80 0", sampleRow: "sample")
        let failing = try #require(
            Self.position(of: "newest history chunk", in: fixture.connection.pendingCommandKindsForTesting)
        )
        // tmux skips the `continue` after this error, so this client's output for the live
        // pane stays paused. Only a new client starts with it running.
        replyToSeedQueue(fixture, history: [["row"], ["row"]], failing: (failing, "capture failed"))

        #expect(await reseed.value == .failed)
        #expect(fixture.connection.connectionState == .reconnecting)
    }

    private static func position(of command: String, in kinds: [RemoteTmuxControlCommandKind]) -> Int? {
        let chunks = kinds.indices.filter {
            if case .capturePaneHistory = kinds[$0] { return true } else { return false }
        }
        switch command {
        case "oldest history chunk": return chunks.first
        case "newest history chunk": return chunks.count > 1 ? chunks.last : nil
        default: break
        }
        return kinds.firstIndex { kind in
            switch (command, kind) {
            case ("alternate screen", .paneAltScreen(7, _)), ("screen", .capturePane(7, _)),
                 ("state", .paneState(7, _)):
                return true
            default:
                return false
            }
        }
    }

    private static func isPane7SeedCommand(_ kind: RemoteTmuxControlCommandKind) -> Bool {
        switch kind {
        case .paneOutputReset(7, _), .paneAltScreen(7, _), .capturePaneHistory(7, _),
             .capturePane(7, _), .paneState(7, _), .paneOutputContinue(7, _):
            return true
        default:
            return false
        }
    }

    // MARK: - Bytes requested

    @Test(.timeLimit(.minutes(1))) func aWideDenseColorHistoryAsksForNoMoreThanTheSeedKeeps() async throws {
        // 100,000 rows on a 200-column pane where every cell changes its 24-bit foreground
        // and background: over 7 KB a row from `capture-pane -e`, about 700 MB in all. The
        // seed keeps only `maximumFullHistoryBytes` of history, and tmux answers a queue's
        // captures back to back through the stdout bridge, so a byte asked for past what
        // the seed keeps is read only to be dropped.
        let fixture = attachedConnection()
        defer { fixture.close() }
        let row = Self.denseColorRow(width: 200)
        let rowBytes = row.utf8.count + 2

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        let sent = try await answerQueriesUntilTheSeedQueue(fixture, shape: "100000 200 0", sampleRow: row)

        let kept = RemoteTmuxControlConnection.maximumFullHistoryBytes
        let planned = Self.requestedHistoryRows(in: sent.queue, historySize: 100_000) * rowBytes
        let sampled = sent.queries.map { Self.requestedHistoryRows(in: $0, historySize: 100_000) }.reduce(0, +)
            * rowBytes
        #expect(planned <= kept, "the queue asks for \(planned) bytes; the seed keeps \(kept)")
        // Rounded down to whole rows, the plan still fills what the seed keeps.
        #expect(planned > kept - rowBytes, "the queue asks for only \(planned) of \(kept) bytes")
        #expect(
            planned + sampled < RemoteTmuxControlConnection.maxPendingStdoutBytes,
            "the load reads \(planned + sampled) bytes through a \(RemoteTmuxControlConnection.maxPendingStdoutBytes)-byte bridge"
        )

        fixture.connection.beginReconnecting()
        #expect(await reseed.value == .failed)
    }

    // MARK: - A full-screen app starting mid-load

    @Test(.timeLimit(.minutes(1))) func aPaneThatSwitchedToTheAlternateScreenKeepsItsScrollback() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }

        var seeds: [RemoteTmuxPaneSeed] = []
        let token = fixture.connection.addObserver(onPaneSeed: { paneID, seed in
            if paneID == 7 { seeds.append(seed) }
            if let deliveryID = seed.deliveryID {
                fixture.connection.settlePaneSeedDelivery(deliveryID, painted: true)
            }
        })
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "40 80 0", sampleRow: "sample")
        // The pane was on the primary screen when its shape was read, and a full-screen
        // app had started by the time tmux ran the queue.
        replyToSeedQueue(fixture, history: [["history-1", "history-2"]], alternateScreen: true)

        #expect(await reseed.value == .alternateScreen)
        // Output was paused for the queue, so its screen still has to be painted, on the
        // alternate screen, which has no scrollback to hold the history rows.
        let painted = String(decoding: try #require(seeds.last).snapshot, as: UTF8.self)
        #expect(painted.hasPrefix("\u{1b}[?1049h"))
        #expect(painted.hasSuffix("screen"))
        #expect(!painted.contains("history-1"))
        // The scrollback the surface already holds stays: there is nothing to replace it.
        #expect(!painted.contains("\u{1b}[3J"))
    }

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

    /// A session mirror whose window 1 holds pane 7 on an 80x24 grid, with every command
    /// its attach sent answered.
    private func mirrorHoldingPane7(_ fixture: Fixture) -> HeldMirror {
        fixture.connection.windowsByID[1] = Self.window(columns: 80, rows: 24)
        fixture.connection.windowOrder = [1]
        fixture.connection.recordPublishedPaneOwnership(windowId: 1, paneIds: [7])
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = manager.selectedWorkspace!
        workspace.isRemoteTmuxMirror = true
        let sessionMirror = RemoteTmuxSessionMirror(
            host: fixture.connection.host,
            sessionName: "work",
            connection: fixture.connection,
            tabManager: manager,
            workspace: workspace
        )
        var number = 20
        while !fixture.connection.pendingCommandKindsForTesting.isEmpty {
            fixture.reply(number: number, lines: [])
            number += 1
        }
        _ = fixture.pipe.fileHandleForReading.availableData
        sessionMirror.clearPendingPaneSeedDeliveries()
        return HeldMirror(mirror: sessionMirror, manager: manager, workspace: workspace)
    }

    /// A mirror with the tab manager and workspace it holds only weakly, so a test keeps
    /// them alive for as long as it keeps this.
    private struct HeldMirror {
        let mirror: RemoteTmuxSessionMirror
        let manager: TabManager
        let workspace: Workspace

        @MainActor func close() {
            mirror.detachObserver()
            withExtendedLifetime((manager, workspace)) {}
        }
    }

    /// Collects nothing and paints every seed, standing in for a mirror whose surface
    /// takes the rows at once. Remove the returned observer when the test ends.
    private func paintingEverySeed(_ fixture: Fixture) -> UUID {
        fixture.connection.addObserver(onPaneSeed: { _, seed in
            if let deliveryID = seed.deliveryID {
                fixture.connection.settlePaneSeedDelivery(deliveryID, painted: true)
            }
        })
    }

    /// Publishes a grid for pane 7 larger than any surface here has applied.
    private func publishLaggingGrid(on connection: RemoteTmuxControlConnection) {
        connection.windowsByID[1] = Self.window(columns: 400, rows: 200)
    }

    private static func window(columns: Int, rows: Int) -> RemoteTmuxWindow {
        RemoteTmuxWindow(
            id: 1,
            width: columns,
            height: rows,
            layout: RemoteTmuxLayoutNode(width: columns, height: rows, x: 0, y: 0, content: .pane(7))
        )
    }

    private static func seed(_ kind: RemoteTmuxPaneSeedKind) -> RemoteTmuxPaneSeed {
        RemoteTmuxPaneSeed(kind: kind, discardedOutput: [], snapshot: Data("rows".utf8), catchUpOutput: [], state: Data())
    }

    /// One row as `capture-pane -e` writes it when every cell changes its 24-bit
    /// foreground and background: an SGR sequence ahead of each character.
    private static func denseColorRow(width: Int) -> String {
        (0..<width).map { cell in
            let red = cell % 256, green = (cell * 7) % 256, blue = (cell * 13) % 256
            return "\u{1b}[38;2;\(red);\(green);\(blue);48;2;\(blue);\(red);\(green)mx"
        }.joined()
    }

    /// The history rows the `capture-pane -S … -E …` commands in `text` ask for.
    private static func requestedHistoryRows(in text: String, historySize: Int) -> Int {
        text.matches(of: #/capture-pane -p -e -S (-\d*) -E (-\d+)/#).map { match in
            let top = match.1 == "-" ? historySize : -(Int(match.1) ?? 0)
            let bottom = -(Int(match.2) ?? 0)
            return max(0, top - bottom + 1)
        }.reduce(0, +)
    }

    /// Answers a reseed's queries until it sends its seed queue: the pane's shape, then
    /// `sampleRow` for every row any other query captures. Returns what it wrote: the
    /// shape query, every other query, and the queue.
    private func answerQueriesUntilTheSeedQueue(
        _ fixture: Fixture,
        shape: String,
        sampleRow: String
    ) async throws -> (shape: String, queries: [String], queue: String) {
        var shapeQuery = ""
        var queries: [String] = []
        var number = 40
        while true {
            try await waitForPendingCommands(on: fixture.connection) { kinds in
                kinds.contains { kind in
                    switch kind {
                    case .rawQuery, .paneState: return true
                    default: return false
                    }
                }
            }
            let text = String(decoding: fixture.pipe.fileHandleForReading.availableData, as: UTF8.self)
            let queued = fixture.connection.pendingCommandKindsForTesting.contains {
                if case .paneState = $0 { return true } else { return false }
            }
            if queued { return (shapeQuery, queries, text) }
            if text.contains("#{history_size}") {
                shapeQuery = text
                fixture.reply(number: number, lines: [shape])
            } else {
                queries.append(text)
                let rows = Self.requestedHistoryRows(in: text, historySize: 0)
                fixture.reply(number: number, lines: Array(repeating: sampleRow, count: rows))
            }
            number += 1
        }
    }

    /// Answers every queued seed command, history chunks in order, starting at
    /// command 41. With `failing`, the command at that position gets the error and,
    /// as tmux does, nothing after it gets a reply.
    private func replyToSeedQueue(
        _ fixture: Fixture,
        history: [[String]],
        alternateScreen: Bool = false,
        failing: (position: Int, error: String)? = nil
    ) {
        var number = 41
        var chunks = history[...]
        for (position, kind) in fixture.connection.pendingCommandKindsForTesting.enumerated() {
            if let failing, position == failing.position {
                fixture.connection.handleMessageForTesting(
                    .commandResult(commandNumber: number, lines: [failing.error], isError: true)
                )
                return
            }
            let lines: [String]
            switch kind {
            case .paneAltScreen: lines = [alternateScreen ? "1" : "0"]
            case .capturePaneHistory: lines = chunks.popFirst() ?? []
            case .capturePane: lines = ["screen"]
            case .paneState: lines = [Self.paneStateLine(cursorX: 0, cursorY: 0)]
            default: lines = []
            }
            fixture.reply(number: number, lines: lines)
            number += 1
        }
    }

    // MARK: - Fixture

    private func waitForPendingCommands(
        on connection: RemoteTmuxControlConnection,
        until condition: ([RemoteTmuxControlCommandKind]) -> Bool
    ) async throws {
        // The reseed runs on the main actor too; sleeping hands it the turn it
        // needs to send its next command. Bounded by the clock so a regression fails.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition(connection.pendingCommandKindsForTesting) { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        if condition(connection.pendingCommandKindsForTesting) { return }
        Issue.record("pending commands never matched: \(connection.pendingCommandKindsForTesting)")
        throw CancellationError()
    }

    private static func paneStateLine(cursorX: Int, cursorY: Int) -> String {
        "cursor_x=\(cursorX),cursor_y=\(cursorY),"
            + "scroll_region_upper=0,scroll_region_lower=23,"
            + "cursor_flag=1,insert_flag=0,keypad_cursor_flag=0,keypad_flag=0,"
            + "wrap_flag=1,origin_flag=0,pane_height=24,"
            + "mouse_all_flag=0,mouse_button_flag=0,mouse_standard_flag=0,"
            + "mouse_sgr_flag=0,mouse_utf8_flag=0"
    }

    private func attachedConnection(
        pendingPaneSeedByteLimit: Int = RemoteTmuxControlConnection.maximumPendingPaneSeedBytes,
        fullHistoryByteBudget: Int = RemoteTmuxControlConnection.maximumFullHistoryBytes
    ) -> Fixture {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "full-history.test"),
            sessionName: "work",
            pendingPaneSeedByteLimit: pendingPaneSeedByteLimit
        )
        connection.fullHistorySeeds.byteBudget = fullHistoryByteBudget
        let pipe = Pipe()
        let writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-full-history-test",
            maxPendingBytes: 1 << 16,
            onFailure: {}
        )
        connection.installStdinWriterForTesting(writer)
        connection.handleMessageForTesting(.enter)
        connection.handleMessageForTesting(.commandResult(commandNumber: 0, lines: [], isError: false))
        // Answer whatever the attach sent next (the window list, and any subscription), so each
        // test starts from an empty queue.
        var number = 1
        while !connection.pendingCommandKindsForTesting.isEmpty {
            connection.handleMessageForTesting(.commandResult(commandNumber: number, lines: [], isError: false))
            number += 1
        }
        _ = pipe.fileHandleForReading.availableData
        return Fixture(connection: connection, writer: writer, pipe: pipe)
    }

    private struct Fixture {
        let connection: RemoteTmuxControlConnection
        let writer: RemoteTmuxControlPipeWriter
        let pipe: Pipe

        @MainActor func reply(number: Int, lines: [String]) {
            connection.handleMessageForTesting(
                .commandResult(commandNumber: number, lines: lines, isError: false)
            )
        }

        @MainActor func close() {
            connection.stop()
            writer.close()
            try? pipe.fileHandleForReading.close()
        }
    }
}
