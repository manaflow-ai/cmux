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
@Suite struct RemoteTmuxFullHistorySeedTests: RemoteTmuxFullHistorySeedTesting {
    // MARK: - The pane's history shape

    @Test func aShapeReplyNeedsAScreenFlagOfZeroOrOne() {
        #expect(RemoteTmuxPaneHistoryShape(reply: "40 80 0")?.isAlternateScreen == false)
        #expect(RemoteTmuxPaneHistoryShape(reply: "40 80 1")?.isAlternateScreen == true)
        // A malformed flag fails the reply rather than reading as the primary screen.
        #expect(RemoteTmuxPaneHistoryShape(reply: "40 80 2") == nil)
        #expect(RemoteTmuxPaneHistoryShape(reply: "40 80 on") == nil)
    }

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
}
